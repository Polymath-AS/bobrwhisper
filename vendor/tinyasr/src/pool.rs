//! Reuse of the big temporary buffers of a pass. A pass allocates and frees hundreds of buffers of 16 KiB to a few MiB;
//! allocators hand such sizes back to the system at once (Android: every use then faults its pages in again, ~15% of
//! the time of a pass on a phone), so they are kept here instead: `zeros` / `copy` take one, `give` returns it. At most
//! `CAP` values are kept, and none after the outermost call returns (`clear`): memory at rest is unchanged.
//! Which buffer a caller gets never changes a result (they are zeroed or overwritten whole).

use alloc::vec::Vec;

/// A buffer of n zeros.
pub fn zeros(n: usize) -> Vec<f32> {
    if let Some(mut v) = imp::take(n) {
        v.clear();
        v.resize(n, 0.0);
        return v;
    }
    alloc::vec![0.0; n]
}

/// A buffer of n values the caller writes whole before reading any (a reused one keeps its old contents).
pub fn any(n: usize) -> Vec<f32> {
    if let Some(mut v) = imp::take(n) {
        v.resize(n, 0.0);
        return v;
    }
    alloc::vec![0.0; n]
}

/// A copy of x.
pub fn copy(x: &[f32]) -> Vec<f32> {
    if let Some(mut v) = imp::take(x.len()) {
        v.clear();
        v.extend_from_slice(x);
        return v;
    }
    x.to_vec()
}

/// A buffer of n `i8` zeros.
pub fn zeros_i8(n: usize) -> Vec<i8> {
    if let Some(mut v) = imp::take_i8(n) {
        v.clear();
        v.resize(n, 0);
        return v;
    }
    alloc::vec![0; n]
}

/// A buffer of n `i8` values the caller writes whole before reading any.
pub fn any_i8(n: usize) -> Vec<i8> {
    if let Some(mut v) = imp::take_i8(n) {
        v.resize(n, 0);
        return v;
    }
    alloc::vec![0; n]
}

pub use imp::{clear, enter, give, give_i8};

#[cfg(feature = "std")]
mod imp {
    use std::cell::Cell;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::{Mutex, TryLockError};

    /// Smaller buffers are the allocator's business (values). 4096 = 16 KiB f32 / 4 KiB i8.
    const MIN: usize = 4096;
    /// Process-wide bounded shared reuse pool (4 MiB f32 / 1 MiB i8 total across ALL threads),
    /// accessed strictly via non-blocking `try_lock()` and cleared when the last `Guard` drops.
    /// Avoiding per-thread TLS pools prevents long-lived GCD/worker threads from hoarding scratch
    /// buffers or inflating macOS/iOS per-thread malloc magazines under high concurrency.
    pub(super) const CAP_SHARED_F32: usize = 1 << 20;
    const CAP_SHARED_I8: usize = 1 << 20;
    /// Release OS pages on macOS/iOS strictly when the last active `Guard` drops (`ACTIVE_GUARDS == 0`)
    /// after releasing >= 4 MiB, ensuring ZERO global malloc zone lock contention during bursts.
    #[cfg(target_vendor = "apple")]
    const PRESSURE_RELIEF_BYTES: usize = 4 * 1024 * 1024;

    #[derive(Default)]
    struct SharedPool {
        free: Vec<Vec<f32>>,
        kept: usize, // sum of their capacities
        free_i8: Vec<Vec<i8>>,
        kept_i8: usize,
    }

    impl SharedPool {
        fn clear(&mut self) -> usize {
            let freed = self.kept.saturating_mul(core::mem::size_of::<f32>()).saturating_add(self.kept_i8);
            self.kept = 0;
            self.kept_i8 = 0;
            self.free.clear();
            self.free_i8.clear();
            freed
        }
    }

    static SHARED: Mutex<SharedPool> = Mutex::new(SharedPool {
        free: Vec::new(),
        kept: 0,
        free_i8: Vec::new(),
        kept_i8: 0,
    });
    static ACTIVE_GUARDS: AtomicUsize = AtomicUsize::new(0);
    #[cfg(target_vendor = "apple")]
    static PENDING_RELEASED_BYTES: AtomicUsize = AtomicUsize::new(0);

    thread_local! {
        static DEPTH: Cell<usize> = const { Cell::new(0) };
    }

    fn try_lock_shared() -> Option<std::sync::MutexGuard<'static, SharedPool>> {
        match SHARED.try_lock() {
            Ok(g) => Some(g),
            Err(TryLockError::Poisoned(e)) => Some(e.into_inner()),
            Err(TryLockError::WouldBlock) => None,
        }
    }

    #[cfg(target_vendor = "apple")]
    #[allow(unsafe_code)]
    fn maybe_relieve_pressure(released_bytes: usize) {
        if released_bytes < PRESSURE_RELIEF_BYTES {
            return;
        }
        unsafe extern "C" {
            fn malloc_zone_pressure_relief(zone: *mut core::ffi::c_void, goal: usize) -> usize;
        }
        // SAFETY: Passing NULL relieves unused pages across all malloc zones; goal = 0 requests
        // maximal pressure relief (documented in <malloc/malloc.h> on macOS 10.7+ / iOS 4.3+).
        unsafe {
            let _ = malloc_zone_pressure_relief(core::ptr::null_mut(), 0);
        }
    }

    /// RAII guard for an active inference pass on the calling thread. Calls `clear()` only when
    /// the very last active pass finishes so concurrent passes never stomp each other's scratch
    /// pool while memory at rest returns to zero.
    pub struct Guard;

    pub fn enter() -> Guard {
        let first = DEPTH
            .try_with(|d| {
                let prev = d.get();
                d.set(prev + 1);
                prev == 0
            })
            .unwrap_or(false);
        if first {
            ACTIVE_GUARDS.fetch_add(1, Ordering::AcqRel);
        }
        Guard
    }

    impl Drop for Guard {
        fn drop(&mut self) {
            let last = DEPTH
                .try_with(|d| {
                    let next = d.get().saturating_sub(1);
                    d.set(next);
                    next == 0
                })
                .unwrap_or(false);
            if last && ACTIVE_GUARDS.fetch_sub(1, Ordering::AcqRel) == 1 {
                let sh_released = {
                    let mut sh = SHARED.lock().unwrap_or_else(|e| e.into_inner());
                    sh.clear()
                };
                #[cfg(target_vendor = "apple")]
                {
                    let pending = PENDING_RELEASED_BYTES
                        .fetch_add(sh_released, Ordering::AcqRel)
                        .saturating_add(sh_released);
                    // Gate global Apple malloc zone pressure relief strictly behind
                    // ACTIVE_GUARDS == 0 so concurrent decode bursts never contend on
                    // libmalloc's global zone lock.
                    if pending >= PRESSURE_RELIEF_BYTES
                        && ACTIVE_GUARDS.load(Ordering::Acquire) == 0
                    {
                        PENDING_RELEASED_BYTES.store(0, Ordering::Release);
                        maybe_relieve_pressure(pending);
                    }
                }
                #[cfg(not(target_vendor = "apple"))]
                let _ = sh_released;
            }
        }
    }

    fn take_from_pool_f32(p: &mut SharedPool, n: usize) -> Option<Vec<f32>> {
        let i = (0..p.free.len())
            .filter(|&i| (n..=2 * n).contains(&p.free[i].capacity()))
            .min_by_key(|&i| p.free[i].capacity())?;
        let v = p.free.swap_remove(i);
        p.kept -= v.capacity();
        Some(v)
    }

    fn take_from_pool_i8(p: &mut SharedPool, n: usize) -> Option<Vec<i8>> {
        let i = (0..p.free_i8.len())
            .filter(|&i| (n..=2 * n).contains(&p.free_i8[i].capacity()))
            .min_by_key(|&i| p.free_i8[i].capacity())?;
        let v = p.free_i8.swap_remove(i);
        p.kept_i8 -= v.capacity();
        Some(v)
    }

    /// The smallest kept buffer that holds n values (and at most 2n: a big one is not spent on a small need).
    pub fn take(n: usize) -> Option<Vec<f32>> {
        if n < MIN {
            return None;
        }
        let mut sh = try_lock_shared()?;
        take_from_pool_f32(&mut sh, n)
    }

    /// A buffer no longer needed (kept in the bounded shared pool up to CAP_SHARED_F32; dropped at once if full or contended).
    pub fn give(v: Vec<f32>) {
        let c = v.capacity();
        if c < MIN {
            return;
        }
        if ACTIVE_GUARDS.load(Ordering::Acquire) > 0 {
            if let Some(mut sh) = try_lock_shared() {
                if sh.kept + c <= CAP_SHARED_F32 {
                    sh.kept += c;
                    sh.free.push(v);
                    return;
                }
            }
        }
        let bytes = c.saturating_mul(core::mem::size_of::<f32>());
        drop(v);
        #[cfg(target_vendor = "apple")]
        let _ = PENDING_RELEASED_BYTES.fetch_add(bytes, Ordering::Relaxed);
        #[cfg(not(target_vendor = "apple"))]
        let _ = bytes;
    }

    /// The smallest kept `i8` buffer that holds n values (and at most 2n).
    pub fn take_i8(n: usize) -> Option<Vec<i8>> {
        if n < MIN {
            return None;
        }
        let mut sh = try_lock_shared()?;
        take_from_pool_i8(&mut sh, n)
    }

    /// An `i8` buffer no longer needed (kept in the bounded shared pool up to CAP_SHARED_I8; dropped at once if full or contended).
    pub fn give_i8(v: Vec<i8>) {
        let c = v.capacity();
        if c < MIN {
            return;
        }
        if ACTIVE_GUARDS.load(Ordering::Acquire) > 0 {
            if let Some(mut sh) = try_lock_shared() {
                if sh.kept_i8 + c <= CAP_SHARED_I8 {
                    sh.kept_i8 += c;
                    sh.free_i8.push(v);
                    return;
                }
            }
        }
        drop(v);
        #[cfg(target_vendor = "apple")]
        let _ = PENDING_RELEASED_BYTES.fetch_add(c, Ordering::Relaxed);
    }

    /// Frees every kept buffer when no inference pass is active.
    pub fn clear() {
        if ACTIVE_GUARDS.load(Ordering::Acquire) == 0 {
            let mut sh = SHARED.lock().unwrap_or_else(|e| e.into_inner());
            let _ = sh.clear();
        }
    }
}

#[cfg(not(feature = "std"))]
mod imp {
    use alloc::vec::Vec;

    pub struct Guard;

    pub fn enter() -> Guard {
        Guard
    }

    pub fn take(_: usize) -> Option<Vec<f32>> {
        None
    }

    pub fn give(_: Vec<f32>) {}

    pub fn take_i8(_: usize) -> Option<Vec<i8>> {
        None
    }

    pub fn give_i8(_: Vec<i8>) {}

    pub fn clear() {}
}

#[cfg(all(test, feature = "std"))]
mod tests {
    use super::*;
    use std::sync::Mutex;

    // Pool tests inspect process-wide shared state (`ACTIVE_GUARDS` / `SHARED`), so serialize them.
    static TEST_LOCK: Mutex<()> = Mutex::new(());

    #[test]
    fn refcounted_guard_defers_clear_until_last_pass_ends() {
        let _lock = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let g1 = enter();
        let g2 = enter();
        let buf = zeros(8192);
        give(buf);
        // Dropping one active pass while another is running must not clear the pool.
        drop(g2);
        clear();
        assert!(imp::take(8192).is_some());
        give(zeros(8192));
        // Dropping the final guard clears the pool back to zero at rest.
        drop(g1);
        assert!(imp::take(8192).is_none());
    }

    #[test]
    fn shared_pool_reuses_across_threads_and_clears_at_rest() {
        let _lock = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let g = enter();
        give(zeros(8192));
        // Worker threads without their own Guard can reuse buffers from the bounded shared pool
        // while an active pass is running, and never retain thread-local buffers after idle.
        let other = std::thread::spawn(|| {
            let v = imp::take(8192);
            assert!(v.is_some());
            give(v.unwrap());
        });
        other.join().unwrap();
        assert!(imp::take(8192).is_some());
        give(zeros(8192));
        drop(g);
        assert!(imp::take(8192).is_none());
    }

    #[test]
    fn bounded_shared_pool_enforces_cap_and_drops_when_idle() {
        let _lock = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        // With no active Guard, give/give_i8 drop buffers immediately so idle memory stays zero.
        clear();
        give(Vec::with_capacity(16_384));
        assert!(imp::take(16_384).is_none());
        give_i8(Vec::with_capacity(16_384));
        assert!(imp::take_i8(16_384).is_none());

        // With an active Guard, buffers up to CAP_SHARED are retained and oversized ones drop.
        let g = enter();
        give(Vec::with_capacity(imp::CAP_SHARED_F32 + 4096));
        assert!(imp::take(imp::CAP_SHARED_F32 + 4096).is_none());
        give(Vec::with_capacity(131_072)); // 512 KiB f32
        assert!(imp::take(131_072).is_some());
        give_i8(Vec::with_capacity(65_536)); // 64 KiB i8
        assert!(imp::take_i8(65_536).is_some());
        give(Vec::with_capacity(131_072));
        drop(g);
        assert!(imp::take(131_072).is_none());
        assert!(imp::take_i8(65_536).is_none());
    }
}
