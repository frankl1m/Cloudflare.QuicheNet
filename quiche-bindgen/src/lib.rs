// lib.rs, import generated codes.
#[allow(dead_code)]
#[allow(non_snake_case)]
#[allow(non_camel_case_types)]
#[allow(non_upper_case_globals)]
mod quiche;

#[allow(dead_code)]
#[allow(non_snake_case)]
#[allow(non_camel_case_types)]
mod quiche_ffi;

// TLS over memory for platforms whose own TLS lacks ALPN. Not part of the generated binding.
mod tls;
