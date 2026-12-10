//! The JSON of FlowDisplayNode's descriptor and context (flow_module.h): keys are the Swift SDK's names, sizes
//! `{width, height}`. The bridge writes descriptors and reads contexts.

use crate::error::ModuleError;
use crate::media::PixelSize;
use crate::node::{DisplayPixelFormat, Hook, NodeContext, NodeDescriptor, NodeSpec, PropertyValue};
use serde_json::{Map, Value, json};
use std::collections::BTreeMap;

impl NodeDescriptor {
    /// FlowDisplayNode.descriptor, keys sorted; `None` for a hook Flow runs no nodes at. `id` is FlowComponentInfo's.
    pub(crate) fn abi_json(&self) -> Option<String> {
        let mut object = json!({
            "hook": self.hook.abi_name()?,
            "isPointwise": self.is_pointwise,
            "readsInput": self.reads_input,
            "qualityLevels": self.quality_levels,
            "properties": self.properties,
            "bindings": self.bindings,
        });
        if let Some(space) = self.color_space {
            object["colorSpace"] = space.abi_name().into();
        }
        if let Some(name) = &self.saved_texture {
            object["savedTexture"] = name.as_str().into();
        }
        Some(object.to_string())
    }
}

impl NodeContext {
    /// FlowDisplayNode.configure's `context`; `null` reads as missing, unknown keys are ignored.
    pub(crate) fn from_json(json: &[u8]) -> Result<Self, ModuleError> {
        let fields = Fields::new(json)?;
        let hook = fields.string("hook")?.and_then(Hook::from_abi_name).ok_or_else(|| fields.error("hook"))?;
        let scaled_size =
            fields.object("scaledSize")?.and_then(pixel_size).ok_or_else(|| fields.error("scaledSize"))?;
        let mut bindings = BTreeMap::new();
        for (name, value) in fields.object("bindings")?.into_iter().flatten() {
            let spec = value.as_object().and_then(node_spec).ok_or_else(|| fields.error(&format!("binding {name}")))?;
            bindings.insert(name.clone(), spec);
        }
        let properties = fields.object("properties")?.into_iter().flatten();
        Ok(Self {
            hook,
            scaled_size,
            properties: properties.map(|(name, value)| (name.clone(), PropertyValue::from(value))).collect(),
            source_peak: fields.number("sourcePeak")?,
            target_peak: fields.number("targetPeak")?,
            bindings,
        })
    }
}

impl From<&Value> for PropertyValue {
    /// A number with a fraction or an exponent, or past `i64`, is a `Double`.
    fn from(value: &Value) -> Self {
        match value {
            Value::Null => Self::Null,
            Value::Bool(value) => Self::Bool(*value),
            Value::Number(number) => {
                number.as_i64().map_or_else(|| Self::Double(number.as_f64().unwrap_or(0.0)), Self::Int)
            }
            Value::String(value) => Self::String(value.clone()),
            Value::Array(values) => Self::Array(values.iter().map(Self::from).collect()),
            Value::Object(values) => {
                Self::Object(values.iter().map(|(key, value)| (key.clone(), Self::from(value))).collect())
            }
        }
    }
}

fn pixel_size(object: &Map<String, Value>) -> Option<PixelSize> {
    let dimension = |key: &str| object.get(key)?.as_i64()?.try_into().ok();
    Some(PixelSize { width: dimension("width")?, height: dimension("height")? })
}

fn node_spec(object: &Map<String, Value>) -> Option<NodeSpec> {
    let offset = object.get("offset")?.as_object()?;
    Some(NodeSpec {
        size: pixel_size(object)?,
        pixel_format: DisplayPixelFormat::from_raw(object.get("pixelFormat")?.as_i64()?)?,
        offset: [offset.get("x")?.as_f64()?, offset.get("y")?.as_f64()?],
    })
}

/// Typed reads of a context's keys: a missing or `null` key is `None`, one of another type an error.
struct Fields(Map<String, Value>);

impl Fields {
    fn new(json: &[u8]) -> Result<Self, ModuleError> {
        match serde_json::from_slice(json) {
            Ok(Value::Object(object)) => Ok(Self(object)),
            _ => Err(ModuleError::failed("context: not a JSON object")),
        }
    }

    fn error(&self, message: &str) -> ModuleError {
        ModuleError::failed(format!("context: {message}"))
    }

    fn string(&self, key: &str) -> Result<Option<&str>, ModuleError> {
        self.value(key, "a string", Value::as_str)
    }

    fn object(&self, key: &str) -> Result<Option<&Map<String, Value>>, ModuleError> {
        self.value(key, "an object", Value::as_object)
    }

    fn number(&self, key: &str) -> Result<Option<f64>, ModuleError> {
        self.value(key, "a number", Value::as_f64)
    }

    fn value<'a, T>(
        &'a self,
        key: &str,
        kind: &str,
        cast: impl FnOnce(&'a Value) -> Option<T>,
    ) -> Result<Option<T>, ModuleError> {
        match self.0.get(key) {
            None | Some(Value::Null) => Ok(None),
            Some(value) => cast(value).map(Some).ok_or_else(|| self.error(&format!("{key} is not {kind}"))),
        }
    }
}
