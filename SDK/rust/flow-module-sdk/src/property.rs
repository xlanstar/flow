//! Properties of the module's own and the JSON of FlowComponentRegistry.register_property (flow_module.h): the registry
//! writes it; `testing::TestHost`, as Flow, reads it.

#[cfg(feature = "testing")]
use crate::error::ModuleError;
use serde_json::json;
#[cfg(feature = "testing")]
use serde_json::{Map, Value};
use std::ops::RangeInclusive;

/// A property of the module's own (`ComponentRegistry::register_property`), e.g. a node's strength: settings.json, MCP,
/// and input.conf set it, and the module's nodes read it by listing its name in `NodeDescriptor::properties`. Flow
/// removes it when the module is deactivated.
///
/// ```no_run
/// # use flow_module_sdk::*;
/// # fn register(components: &ComponentRegistry, host: ModuleHost) -> Result<(), ModuleError> {
/// components.register_property(PropertyDescriptor {
///     name: host.component_id("strength"),
///     kind: PropertyKind::Double { default: 40.0, range: Some(0.0..=100.0) },
///     savable: true,
///     summary: "Sharpening strength, 0 ... 100 (clamped).".into(),
/// })
/// # }
/// ```
#[derive(Debug, Clone, PartialEq)]
pub struct PropertyDescriptor {
    /// The module's id, a dot, and a name, as a component id (`ModuleHost::component_id`).
    pub name: String,
    pub kind: PropertyKind,
    /// settings.json may hold it.
    pub savable: bool,
    /// One English sentence, e.g. for MCP.
    pub summary: String,
}

/// The value type of a property and its default, within any limits.
#[derive(Debug, Clone, PartialEq)]
pub enum PropertyKind {
    Bool {
        default: bool,
    },
    /// Values are clamped to `range`.
    Int {
        default: i64,
        range: Option<RangeInclusive<i64>>,
    },
    /// Values are clamped to `range`.
    Double {
        default: f64,
        range: Option<RangeInclusive<f64>>,
    },
    String {
        default: String,
    },
    /// One of `choices`, as a string.
    Choice {
        default: String,
        choices: Vec<String>,
    },
}

impl PropertyDescriptor {
    pub(crate) fn abi_json(&self) -> String {
        let mut object = json!({ "name": self.name, "savable": self.savable, "summary": self.summary });
        let (kind, default) = match &self.kind {
            PropertyKind::Bool { default } => ("bool", json!(default)),
            PropertyKind::Int { default, range } => {
                if let Some(range) = range {
                    object["minimum"] = json!(range.start());
                    object["maximum"] = json!(range.end());
                }
                ("int", json!(default))
            }
            PropertyKind::Double { default, range } => {
                // JSON has no infinity: an infinite bound is the same as none.
                if let Some(range) = range {
                    for (key, bound) in [("minimum", range.start()), ("maximum", range.end())] {
                        if !bound.is_infinite() {
                            object[key] = json!(bound);
                        }
                    }
                }
                ("double", json!(default))
            }
            PropertyKind::String { default } => ("string", json!(default)),
            PropertyKind::Choice { default, choices } => {
                object["choices"] = json!(choices);
                ("choice", json!(default))
            }
        };
        object["type"] = kind.into();
        object["default"] = default;
        object.to_string()
    }

    /// Reads it as Flow does, with Flow's messages: `name` must start with `name_prefix`, the module's id and a dot.
    #[cfg(feature = "testing")]
    pub(crate) fn from_abi_json(json: &str, name_prefix: &str) -> Result<Self, ModuleError> {
        let fields = Fields::new(json)?;
        let name = fields.string("name")?.ok_or_else(|| fields.error("no name"))?;
        if !name.starts_with(name_prefix) || name.len() == name_prefix.len() {
            return Err(fields
                .error(&format!("name \"{name}\" must start with \"{name_prefix}\" (the manifest's id and a dot)")));
        }
        let summary = fields.string("summary")?.ok_or_else(|| fields.error("no summary"))?;
        let savable = fields.value("savable", "a boolean", Value::as_bool)?.unwrap_or(false);
        let kind = match fields.string("type")? {
            Some("bool") => PropertyKind::Bool {
                default: fields
                    .value("default", "a boolean", Value::as_bool)?
                    .ok_or_else(|| fields.error("default is not a boolean"))?,
            },
            Some("int") => {
                let default = fields
                    .value("default", "an integer", integer)?
                    .ok_or_else(|| fields.error("default is not an integer"))?;
                let (minimum, maximum) =
                    (fields.value("minimum", "an integer", integer)?, fields.value("maximum", "an integer", integer)?);
                let range = fields.range(minimum.unwrap_or(i64::MIN), maximum.unwrap_or(i64::MAX), default)?;
                PropertyKind::Int { default, range: (minimum.is_some() || maximum.is_some()).then_some(range) }
            }
            Some("double") => {
                let default = fields
                    .value("default", "a number", Value::as_f64)?
                    .ok_or_else(|| fields.error("default is not a number"))?;
                let (minimum, maximum) = (
                    fields.value("minimum", "a number", Value::as_f64)?,
                    fields.value("maximum", "a number", Value::as_f64)?,
                );
                let range =
                    fields.range(minimum.unwrap_or(f64::NEG_INFINITY), maximum.unwrap_or(f64::INFINITY), default)?;
                PropertyKind::Double { default, range: (minimum.is_some() || maximum.is_some()).then_some(range) }
            }
            Some("string") => PropertyKind::String {
                default: fields.string("default")?.ok_or_else(|| fields.error("default is not a string"))?.to_owned(),
            },
            Some("choice") => {
                let choices: Vec<String> = fields
                    .value("choices", "an array of strings", |value| {
                        value.as_array()?.iter().map(|choice| choice.as_str().map(str::to_owned)).collect()
                    })?
                    .unwrap_or_default();
                if choices.is_empty() {
                    return Err(fields.error("no choices"));
                }
                match fields.string("default")? {
                    Some(default) if choices.iter().any(|choice| choice == default) => {
                        PropertyKind::Choice { default: default.to_owned(), choices }
                    }
                    _ => return Err(fields.error("default is not one of the choices")),
                }
            }
            Some(other) => return Err(fields.error(&format!("unknown type {other}"))),
            None => return Err(fields.error("no type")),
        };
        Ok(Self { name: name.to_owned(), kind, savable, summary: summary.to_owned() })
    }
}

/// An integer as Flow reads one: an `i64`, or a number without a fraction in its range.
#[cfg(feature = "testing")]
fn integer(value: &Value) -> Option<i64> {
    const LIMIT: f64 = 9_223_372_036_854_775_808.0; // 2^63
    value.as_i64().or_else(|| {
        value
            .as_f64()
            .filter(|number| number.fract() == 0.0 && (-LIMIT..LIMIT).contains(number))
            .map(|number| number as i64)
    })
}

/// Typed reads of the descriptor's keys, as Flow's: a missing key is `None`, one of another type (`null` too) an error.
#[cfg(feature = "testing")]
struct Fields(Map<String, Value>);

#[cfg(feature = "testing")]
impl Fields {
    fn new(json: &str) -> Result<Self, ModuleError> {
        match serde_json::from_str(json) {
            Ok(Value::Object(object)) => Ok(Self(object)),
            _ => Err(ModuleError::failed("property: not a JSON object")),
        }
    }

    fn error(&self, message: &str) -> ModuleError {
        ModuleError::failed(format!("property: {message}"))
    }

    fn string(&self, key: &str) -> Result<Option<&str>, ModuleError> {
        self.value(key, "a string", Value::as_str)
    }

    fn value<'a, T>(
        &'a self,
        key: &str,
        kind: &str,
        cast: impl FnOnce(&'a Value) -> Option<T>,
    ) -> Result<Option<T>, ModuleError> {
        match self.0.get(key) {
            None => Ok(None),
            Some(value) => cast(value).map(Some).ok_or_else(|| self.error(&format!("{key} is not {kind}"))),
        }
    }

    fn range<T: PartialOrd>(&self, minimum: T, maximum: T, default: T) -> Result<RangeInclusive<T>, ModuleError> {
        if minimum > maximum {
            return Err(self.error("minimum is above maximum"));
        }
        let range = minimum..=maximum;
        if !range.contains(&default) {
            return Err(self.error("default is outside minimum ... maximum"));
        }
        Ok(range)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Flow's checks and messages, as FlowExternalTests check of Flow.
    #[test]
    fn reading_fails_as_in_flow() {
        let cases = [
            ("[]", "property: not a JSON object"),
            (r#"{"type": "bool"}"#, "property: no name"),
            (
                r#"{"name": "com.example.other.x"}"#,
                r#"property: name "com.example.other.x" must start with "com.example.test." (the manifest's id and a dot)"#,
            ),
            (
                r#"{"name": "com.example.test."}"#,
                r#"property: name "com.example.test." must start with "com.example.test." (the manifest's id and a dot)"#,
            ),
            (r#"{"name": "com.example.test.x"}"#, "property: no summary"),
            (r#"{"name": "com.example.test.x", "summary": "X.", "savable": 1}"#, "property: savable is not a boolean"),
            (r#"{"name": "com.example.test.x", "summary": "X."}"#, "property: no type"),
            (r#"{"name": "com.example.test.x", "summary": "X.", "type": "time"}"#, "property: unknown type time"),
            (
                r#"{"name": "com.example.test.x", "summary": "X.", "type": "bool", "default": 1}"#,
                "property: default is not a boolean",
            ),
            (
                r#"{"name": "com.example.test.x", "summary": "X.", "type": "int", "default": 0.5}"#,
                "property: default is not an integer",
            ),
            (
                r#"{"name": "com.example.test.x", "summary": "X.", "type": "int", "default": 0, "maximum": 9223372036854775808}"#,
                "property: maximum is not an integer",
            ),
            (
                r#"{"name": "com.example.test.x", "summary": "X.", "type": "int", "default": 0, "minimum": 2, "maximum": 1}"#,
                "property: minimum is above maximum",
            ),
            (
                r#"{"name": "com.example.test.x", "summary": "X.", "type": "double", "default": 2, "maximum": 1}"#,
                "property: default is outside minimum ... maximum",
            ),
            (
                r#"{"name": "com.example.test.x", "summary": "X.", "type": "double", "default": "2"}"#,
                "property: default is not a number",
            ),
            (
                r#"{"name": "com.example.test.x", "summary": "X.", "type": "string"}"#,
                "property: default is not a string",
            ),
            (
                r#"{"name": "com.example.test.x", "summary": "X.", "type": "choice", "default": "a", "choices": []}"#,
                "property: no choices",
            ),
            (
                r#"{"name": "com.example.test.x", "summary": "X.", "type": "choice", "default": "c", "choices": ["a", "b"]}"#,
                "property: default is not one of the choices",
            ),
        ];
        for (json, message) in cases {
            assert_eq!(
                PropertyDescriptor::from_abi_json(json, "com.example.test."),
                Err(ModuleError::failed(message)),
                "{json}"
            );
        }
    }

    /// JSON has no infinity or NaN: an infinite bound is left out, a NaN default is refused as in Flow.
    #[test]
    fn non_finite_numbers() {
        let read = |kind| {
            let property =
                PropertyDescriptor { name: "com.example.test.x".into(), kind, savable: false, summary: "X.".into() };
            PropertyDescriptor::from_abi_json(&property.abi_json(), "com.example.test.").map(|property| property.kind)
        };
        let positive = PropertyKind::Double { default: 1.0, range: Some(0.0..=f64::INFINITY) };
        assert_eq!(read(positive.clone()), Ok(positive));
        let nan = PropertyKind::Double { default: f64::NAN, range: None };
        assert_eq!(read(nan), Err(ModuleError::failed("property: default is not a number")));
    }

    /// Flow reads a whole number as an integer.
    #[test]
    fn whole_numbers_are_integers() {
        let json = r#"{"name": "com.example.test.x", "summary": "X.", "type": "int", "default": 2.0}"#;
        let property = PropertyDescriptor::from_abi_json(json, "com.example.test.").unwrap();
        assert_eq!(property.kind, PropertyKind::Int { default: 2, range: None });
    }
}
