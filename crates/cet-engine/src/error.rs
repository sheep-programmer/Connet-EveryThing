use std::fmt;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EngineError(pub String);
impl EngineError {
    pub fn invalid(message: impl Into<String>) -> Self {
        Self(message.into())
    }
}
impl fmt::Display for EngineError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}
impl std::error::Error for EngineError {}
impl From<cet_model::ModelError> for EngineError {
    fn from(error: cet_model::ModelError) -> Self {
        Self(error.to_string())
    }
}
pub type Result<T> = std::result::Result<T, EngineError>;
