//! EasyScanner's C bridge for the iOS app: `include/easyscanner.h` over
//! `easyscanner-engine`, the same calls as the Android app's JNI bridge
//! (`../android`). Every call for one engine comes from one thread at a time.
//!
//! Strings go in as NUL-terminated UTF-8 and come out as strings the caller
//! gives back to [`es_string_free`]. A call that fails returns its fallback
//! and leaves the reason in `error` (freed the same way), and a panic in the
//! engine is such a failure: it never unwinds into Swift.

use std::ffi::{CStr, CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::PathBuf;

use easyscanner_engine::{Engine, FrameMeta, YuvFrame};

/// One bi- or tri-planar 4:2:0 frame, as `CVPixelBuffer` hands it out.
#[repr(C)]
pub struct EsFrame {
    pub width: usize,
    pub height: usize,
    pub y: *const u8,
    pub y_len: usize,
    pub y_stride: usize,
    pub u: *const u8,
    pub u_len: usize,
    pub v: *const u8,
    pub v_len: usize,
    pub uv_stride: usize,
    pub uv_pixel_stride: usize,
    pub timestamp_ns: i64,
    /// Each −1 when the camera did not report it.
    pub exposure_ns: i64,
    pub skew_ns: i64,
    pub duration_ns: i64,
}

fn c_string(s: &str) -> *mut c_char {
    // an inner NUL would end the string early: it goes, the text stays
    CString::new(s.replace('\0', " ")).map_or(std::ptr::null_mut(), CString::into_raw)
}

unsafe fn text<'a>(s: *const c_char) -> Result<&'a str, String> {
    if s.is_null() {
        return Ok("");
    }
    // SAFETY: the caller passes a NUL-terminated string that outlives the call.
    unsafe { CStr::from_ptr(s) }.to_str().map_err(|e| format!("not UTF-8: {e}"))
}

unsafe fn slice<'a, T>(p: *const T, n: usize) -> Result<&'a [T], String> {
    if n == 0 {
        return Ok(&[]);
    }
    if p.is_null() {
        return Err("a null buffer".into());
    }
    // SAFETY: the caller owns `n` elements at `p` for the length of the call.
    Ok(unsafe { std::slice::from_raw_parts(p, n) })
}

unsafe fn guard<R>(error: *mut *mut c_char, fallback: R, f: impl FnOnce() -> Result<R, String>) -> R {
    let why = match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(r)) => return r,
        Ok(Err(e)) => e,
        Err(p) => {
            let what = p.downcast_ref::<String>().cloned().or_else(|| p.downcast_ref::<&str>().map(|s| s.to_string()));
            format!("engine panic: {}", what.unwrap_or_else(|| "unknown".into()))
        }
    };
    log::error!("{why}");
    if !error.is_null() {
        // SAFETY: the caller passes a writable place, or null.
        unsafe { *error = c_string(&why) };
    }
    fallback
}

unsafe fn engine<'a>(e: *mut Engine) -> Result<&'a mut Engine, String> {
    // SAFETY: `e` came from es_engine_new, and one thread at a time uses it.
    unsafe { e.as_mut() }.ok_or_else(|| "engine is null".to_string())
}

/// # Safety
/// `s` is a string this bridge returned, or null; it is not used afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn es_string_free(s: *mut c_char) {
    if !s.is_null() {
        drop(unsafe { CString::from_raw(s) });
    }
}

/// # Safety
/// See the crate's documentation; `dir` is a NUL-terminated path.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn es_engine_new(dir: *const c_char, error: *mut *mut c_char) -> *mut Engine {
    unsafe {
        guard(error, std::ptr::null_mut(), || {
            let e = Engine::new(PathBuf::from(text(dir)?))?;
            Ok(Box::into_raw(Box::new(e)))
        })
    }
}

/// # Safety
/// `e` came from [`es_engine_new`], or is null; it is not used afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn es_engine_free(e: *mut Engine) {
    if !e.is_null() {
        let _ = catch_unwind(AssertUnwindSafe(|| drop(unsafe { Box::from_raw(e) })));
    }
}

/// # Safety
/// See the crate's documentation.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn es_engine_configure(e: *mut Engine, json: *const c_char, error: *mut *mut c_char) -> bool {
    unsafe { guard(error, false, || engine(e)?.configure(text(json)?).map(|()| true)) }
}

/// # Safety
/// See the crate's documentation.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn es_engine_command(e: *mut Engine, code: i32, arg: *const c_char, error: *mut *mut c_char) -> *mut c_char {
    unsafe { guard(error, std::ptr::null_mut(), || Ok(c_string(&engine(e)?.command(code, text(arg)?)))) }
}

/// # Safety
/// See the crate's documentation.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn es_engine_messages(e: *mut Engine, error: *mut *mut c_char) -> *mut c_char {
    unsafe { guard(error, std::ptr::null_mut(), || Ok(c_string(&engine(e)?.messages()))) }
}

/// # Safety
/// `ts` holds `n` values and `xyz` `3n`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn es_engine_imu(e: *mut Engine, kind: i32, ts: *const i64, xyz: *const f32, n: usize) {
    unsafe {
        guard(std::ptr::null_mut(), (), || {
            engine(e)?.imu_samples(kind, slice(ts, n)?, slice(xyz, 3 * n)?);
            Ok(())
        })
    }
}

/// Process one frame. Returns the number of floats written to `out`,
/// `-needed` when `out` is too small (nothing written), or 0 on an error.
///
/// # Safety
/// The planes of `f` hold the lengths it gives, and `out` holds `cap` floats.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn es_engine_process(
    e: *mut Engine,
    f: *const EsFrame,
    out: *mut f32,
    cap: usize,
    error: *mut *mut c_char,
) -> i64 {
    unsafe {
        guard(error, 0, || {
            let f = f.as_ref().ok_or("frame is null")?;
            let frame = YuvFrame {
                width: f.width,
                height: f.height,
                y: slice(f.y, f.y_len)?,
                y_stride: f.y_stride,
                u: slice(f.u, f.u_len)?,
                v: slice(f.v, f.v_len)?,
                uv_stride: f.uv_stride,
                uv_pixel_stride: f.uv_pixel_stride,
            };
            let meta = FrameMeta::from_ns(f.exposure_ns, f.skew_ns, f.duration_ns);
            let en = engine(e)?;
            let data = en.process_with(&frame, f.timestamp_ns, &meta, "analysis")?;
            let n = data.len();
            if n > cap || out.is_null() {
                return Ok(-(n as i64));
            }
            std::ptr::copy_nonoverlapping(data.as_ptr(), out, n);
            en.clear_events();
            Ok(n as i64)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    unsafe fn take(s: *mut c_char) -> String {
        assert!(!s.is_null());
        let t = unsafe { CStr::from_ptr(s) }.to_str().unwrap().to_owned();
        unsafe { es_string_free(s) };
        t
    }

    #[test]
    fn a_frame_goes_through_and_a_bad_one_says_why() {
        let dir = std::env::temp_dir().join(format!("es-ios-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = CString::new(dir.to_str().unwrap()).unwrap();
        unsafe {
            let mut err = std::ptr::null_mut();
            let e = es_engine_new(path.as_ptr(), &mut err);
            assert!(!e.is_null() && err.is_null());
            assert!(es_engine_configure(e, c"{}".as_ptr(), &mut err));
            assert!(take(es_engine_messages(e, &mut err)).starts_with('{'));
            let (w, h) = (640usize, 480usize);
            let y = vec![90u8; w * h];
            let uv = vec![128u8; w * h / 2];
            let mut f = EsFrame {
                width: w, height: h, y: y.as_ptr(), y_len: y.len(), y_stride: w,
                u: uv.as_ptr(), u_len: uv.len(), v: uv.as_ptr().add(1), v_len: uv.len() - 1,
                uv_stride: w, uv_pixel_stride: 2,
                timestamp_ns: 1_000_000_000, exposure_ns: 8_000_000, skew_ns: -1, duration_ns: -1,
            };
            let need = es_engine_process(e, &f, std::ptr::null_mut(), 0, &mut err);
            assert!(need < 0 && err.is_null());
            let mut out = vec![0f32; 1 << 16];
            f.timestamp_ns += 33_000_000;
            assert!(es_engine_process(e, &f, out.as_mut_ptr(), out.len(), &mut err) > 0);
            f.y_len = 10;
            assert_eq!(es_engine_process(e, &f, out.as_mut_ptr(), out.len(), &mut err), 0);
            assert!(!take(err).is_empty());
            es_engine_free(e);
        }
        let _ = std::fs::remove_dir_all(&dir);
    }
}
