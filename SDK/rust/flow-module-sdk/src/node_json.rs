//! The JSON of FlowDisplayNode's descriptor and context (flow_module.h): keys are the Swift SDK's names, sizes
//! `{width, height}`. The bridge writes descriptors and reads contexts; `testing::TestHost`, as Flow, the reverse.

use crate::error::ModuleError;
use crate::media::PixelSize;
#[cfg(feature = "testing")]
use crate::node::NodeColorSpace;
use crate::node::{Hook, NodeContext, NodeDescriptor, NodeSpec, PropertyValue, TextureFormat};
use serde_json::{Map, Value, json};
use std::collections::BTreeMap;

impl NodeDescriptor {
    /// FlowDisplayNode.descriptor of a node, or of a sampler if `is_sampler`, keys sorted; `None` for a hook Flow runs
    /// no nodes at. `id` is FlowComponentInfo's.
    pub(crate) fn abi_json(&self, is_sampler: bool) -> Option<String> {
        let mut object = json!({
            "hook": self.hook.abi_name()?,
            "isPointwise": self.is_pointwise,
            "isSampler": is_sampler,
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

    /// The descriptor JSON's "isSampler", which is not a field: the node's trait says it.
    #[cfg(feature = "testing")]
    pub(crate) fn is_sampler_in_abi_json(json: &str) -> Result<bool, ModuleError> {
        Ok(Fields::new(json.as_bytes())?.value("isSampler", "a boolean", Value::as_bool)?.unwrap_or(false))
    }

    /// The descriptor of node `id` Flow reads from `json`.
    #[cfg(feature = "testing")]
    pub(crate) fn from_abi_json(id: &str, json: &str) -> Result<Self, ModuleError> {
        let fields = Fields::new(json.as_bytes())?;
        let strings = |key: &str| -> Result<Vec<String>, ModuleError> {
            let list = fields.value(key, "an array", Value::as_array)?.into_iter().flatten();
            list.map(|value| {
                value.as_str().map(str::to_owned).ok_or_else(|| fields.error(&format!("{key} has a non-string")))
            })
            .collect()
        };
        let color_space = match fields.string("colorSpace")? {
            Some(name) => Some(NodeColorSpace::from_abi_name(name).ok_or_else(|| fields.error("colorSpace"))?),
            None => None,
        };
        Ok(Self {
            id: id.to_owned(),
            hook: fields.string("hook")?.and_then(Hook::from_abi_name).ok_or_else(|| fields.error("hook"))?,
            is_pointwise: fields.value("isPointwise", "a boolean", Value::as_bool)?.unwrap_or(false),
            reads_input: fields.value("readsInput", "a boolean", Value::as_bool)?.unwrap_or(true),
            color_space,
            quality_levels: fields.value("qualityLevels", "a count", Value::as_u64)?.map_or(1, |levels| levels as u32),
            properties: strings("properties")?,
            bindings: strings("bindings")?,
            saved_texture: fields.string("savedTexture")?.map(str::to_owned),
        })
    }
}

impl NodeContext {
    /// FlowDisplayNode.configure's `context`, as Flow writes it.
    #[cfg(feature = "testing")]
    pub(crate) fn abi_json(&self) -> String {
        let size = |size: PixelSize| json!({ "width": size.width, "height": size.height });
        let bindings: Map<String, Value> = self
            .bindings
            .iter()
            .map(|(name, spec)| {
                let mut object = size(spec.size);
                object["pixelFormat"] = spec.pixel_format.raw().into();
                object["offset"] = json!({ "x": spec.offset[0], "y": spec.offset[1] });
                (name.clone(), object)
            })
            .collect();
        let properties: Map<String, Value> =
            self.properties.iter().map(|(name, value)| (name.clone(), Value::from(value))).collect();
        json!({
            "hook": self.hook.abi_name(),
            "sourceSize": size(self.source_size),
            "scaledSize": size(self.scaled_size),
            "properties": properties,
            "sourcePeak": self.source_peak,
            "targetPeak": self.target_peak,
            "bindings": bindings,
            "arguments": self.arguments.iter().map(|(name, value)| (name.clone(), Value::from(value))).collect::<Map<_, _>>(),
        })
        .to_string()
    }
}

impl From<&PropertyValue> for Value {
    fn from(value: &PropertyValue) -> Self {
        match value {
            PropertyValue::Null => Self::Null,
            PropertyValue::Bool(value) => Self::Bool(*value),
            PropertyValue::Int(value) => (*value).into(),
            PropertyValue::Double(value) => (*value).into(),
            PropertyValue::String(value) => value.as_str().into(),
            PropertyValue::Array(values) => Self::Array(values.iter().map(Self::from).collect()),
            PropertyValue::Object(values) => {
                Self::Object(values.iter().map(|(key, value)| (key.clone(), Self::from(value))).collect())
            }
        }
    }
}

impl NodeContext {
    /// FlowDisplayNode.configure's `context`; `null` reads as missing, unknown keys are ignored.
    pub(crate) fn from_json(json: &[u8]) -> Result<Self, ModuleError> {
        let fields = Fields::new(json)?;
        let hook = fields.string("hook")?.and_then(Hook::from_abi_name).ok_or_else(|| fields.error("hook"))?;
        let source_size =
            fields.object("sourceSize")?.and_then(pixel_size).ok_or_else(|| fields.error("sourceSize"))?;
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
            source_size,
            scaled_size,
            properties: properties.map(|(name, value)| (name.clone(), PropertyValue::from(value))).collect(),
            source_peak: fields.number("sourcePeak")?,
            target_peak: fields.number("targetPeak")?,
            bindings,
            arguments: fields
                .object("arguments")?
                .into_iter()
                .flatten()
                .map(|(name, value)| (name.clone(), value.into()))
                .collect(),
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
        pixel_format: TextureFormat::from_raw(object.get("pixelFormat")?.as_i64()?)?,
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
