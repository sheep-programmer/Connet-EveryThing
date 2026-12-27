//! Minimal build of the same directory API used by cet-ffi. Used when
//! shipping a new UI on top of an already deployed desktop engine.
use std::ffi::{CStr, CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};

#[path = "../../cet-ffi/src/workspace_scope.rs"]
mod workspace_scope;

unsafe fn read_str<'a>(s: *const c_char) -> Option<&'a str> {
    if s.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(s) }.to_str().ok()
}

fn guarded(operation: impl FnOnce() -> String) -> *mut c_char {
    catch_unwind(AssertUnwindSafe(operation))
        .ok()
        .and_then(|text| CString::new(text).ok())
        .map_or(std::ptr::null_mut(), CString::into_raw)
}

/// # Safety
/// Pass only a pointer returned by this library and only once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cet_string_free(text: *mut c_char) {
    if !text.is_null() {
        drop(unsafe { CString::from_raw(text) });
    }
}
