use flow_module_sdk_sys::*;
use std::fmt;

/// A `FLOW_ERROR_*`. `Debug` prints its name, e.g. `INCOMPATIBLE`; `Display` prints it in lowercase, as Flow does.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub struct ErrorCode(pub i32);

impl ErrorCode {
    pub const FAILED: Self = Self(FLOW_ERROR_FAILED);
    /// The video decoder recovered but lost its reference frames: Flow keeps it, flushes it, and decodes again from the
    /// keyframe before the current position.
    pub const RESET_REQUIRED: Self = Self(FLOW_ERROR_RESET_REQUIRED);
    /// A component with the same id is registered.
    pub const DUPLICATE: Self = Self(FLOW_ERROR_DUPLICATE);
    /// The module was deactivated.
    pub const REVOKED: Self = Self(FLOW_ERROR_REVOKED);
    /// A capability is missing from Flow or from `FlowModule::USES`.
    pub const INCOMPATIBLE: Self = Self(FLOW_ERROR_INCOMPATIBLE);

    /// The name of its `FLOW_ERROR_*`; `None` for another code.
    fn name(self) -> Option<&'static str> {
        Some(match self {
            Self::FAILED => "FAILED",
            Self::RESET_REQUIRED => "RESET_REQUIRED",
            Self::DUPLICATE => "DUPLICATE",
            Self::REVOKED => "REVOKED",
            Self::INCOMPATIBLE => "INCOMPATIBLE",
            _ => return None,
        })
    }
}

impl fmt::Debug for ErrorCode {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self.name() {
            Some(name) => formatter.write_str(name),
            None => write!(formatter, "ErrorCode({})", self.0),
        }
    }
}

impl fmt::Display for ErrorCode {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self.name() {
            Some(name) => formatter.write_str(&name.to_ascii_lowercase()),
            None => write!(formatter, "{}", self.0),
        }
    }
}

/// A `FLOW_ERROR_*` with its message: what a call to Flow failed with, and what a module returns to fail with a
/// specific code. Any `std::error::Error` converts to it with `?` as `ErrorCode::FAILED` and its description, so it
/// does not implement `Error` itself: where one is needed, convert it with `.map_err(|error| error.to_string())`.
/// `Display` prints `message (code)`, e.g. `Flow lacks media.demuxer (incompatible)`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ModuleError {
    pub code: ErrorCode,
    /// A short English phrase for logs.
    pub message: String,
}

impl ModuleError {
    pub fn new(code: ErrorCode, message: impl Into<String>) -> Self {
        Self { code, message: message.into() }
    }

    /// `ErrorCode::FAILED` with `message`.
    pub fn failed(message: impl Into<String>) -> Self {
        Self::new(ErrorCode::FAILED, message)
    }
}

impl fmt::Display for ModuleError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "{} ({})", self.message, self.code)
    }
}

impl<E: std::error::Error> From<E> for ModuleError {
    fn from(error: E) -> Self {
        Self::failed(error.to_string())
    }
}
