//! Raw bindings of `flow_module.h`, the C ABI of Flow's third-party modules, as bindgen generates them; its comments
//! hold the rules. The `flow-module-sdk` crate wraps them in Rust types.
#![no_std]
#![allow(non_camel_case_types, non_upper_case_globals, clippy::all)]

include!("bindings.rs");
