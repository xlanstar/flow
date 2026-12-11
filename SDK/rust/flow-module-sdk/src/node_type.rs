//! Node types, as flow_module.h's FlowNodeType carries them, and the JSON of their parameters and arguments: the
//! registry writes parameters and reads arguments; `testing::TestHost`, as Flow, the reverse.

use crate::abi::{AbiStruct, bytes, drop_context, guard, into_context, report, slice};
use crate::error::{ErrorCode, ModuleError};
use crate::frame::pass_filter_node;
use crate::host::ModuleHost;
use crate::node::{EntryNode, PropertyValue, ShaderNode, made_node, pass_display_node, pass_sampler_node};
use flow_module_sdk_sys::*;
#[cfg(feature = "testing")]
use serde_json::Map;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::ffi::c_void;
use std::ops::RangeInclusive;

/// A parameter of a node type: a key of its entries, which Flow's editor shows as a control.
#[derive(Debug, Clone, PartialEq)]
pub struct NodeParameter {
    /// Its key in an entry; neither `type` nor `bypass`.
    pub name: String,
    /// English.
    pub title: String,
    pub kind: NodeParameterKind,
    /// Of `kind`, as an entry holds it: `Int` for an integer, `Double` for another number, `Bool`, or a `String` among
    /// the choices.
    pub default: PropertyValue,
}

#[derive(Debug, Clone, PartialEq)]
pub enum NodeParameterKind {
    /// Clamped to `range`, which must be finite; `integer` rounds to an integer, so its bounds must round within `i64`.
    Number {
        range: RangeInclusive<f64>,
        integer: bool,
    },
    Bool,
    /// One of these strings.
    Choice(Vec<String>),
}

/// The values of an entry, by parameter name.
pub type NodeArguments = BTreeMap<String, PropertyValue>;

/// The graph a node type's entries run in, and the list users add them to.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum NodeGraph {
    /// `render.frame-nodes`: `EntryNode::Filter`s, before decoded frames are queued.
    Frame,
    /// `render.display-nodes`: `EntryNode::Shader`s and `Sampler`s, within their hook.
    Display,
}

impl NodeGraph {
    /// Its name in Flow's messages.
    fn name(self) -> &'static str {
        match self {
            Self::Frame => "Frame Graph",
            Self::Display => "Display Graph",
        }
    }
}

/// A kind of node users add to `render.display-nodes` or `render.frame-nodes` by its `graph`, each entry an instance
/// with its own arguments, e.g. a shader with its settings (`ComponentRegistry::register_node_type`, capability
/// `NODE_TYPE`; its nodes need `DISPLAY_NODE` and `DISPLAY_NODE_METAL4`, its samplers `DISPLAY_SAMPLER_METAL4`, its
/// filter nodes `FRAME_NODE` and `FRAME_NODE_METAL4`). Flow lists it in `render.node-types`; its entries' nodes run in
/// the order of the list, within their hook in the Display Graph. Its methods take `&self`, as Flow may call several at
/// once.
pub trait NodeType: Send + Sync + 'static {
    /// What entries name in `type`: the module's id, a dot, and a name (`ModuleHost::component_id`).
    fn id(&self) -> &str;
    /// English, shown where users add entries.
    fn title(&self) -> &str;
    /// The graph its entries run in; `NodeGraph::Display` by default.
    fn graph(&self) -> NodeGraph {
        NodeGraph::Display
    }
    /// Keys of its entries besides `type` and `bypass`, in order.
    fn parameters(&self) -> Vec<NodeParameter>;
    /// Any thread but the main one, possibly several at once; may block, e.g. to compile. The nodes of an entry from
    /// its `arguments` (one per parameter, normalized by `parameters`), in the order they run: for `NodeGraph::Display`
    /// shaders or samplers, run within their hook, for `NodeGraph::Frame` filters. Their ids start with the module's id
    /// and a dot, and entries may share them. Fail to leave the entry out; Flow's statistics show why. Flow drops the
    /// nodes once it no longer uses the entry's, e.g. once it is removed, and makes a Frame Graph entry again each time
    /// it builds the graph, e.g. for each file it opens.
    fn make(&self, arguments: &NodeArguments) -> Result<Vec<EntryNode>, ModuleError>;
    /// `NodeGraph::Display` only. Main thread; must not block: whether `nodes`, which `make` returned for an entry, take
    /// its changed `arguments` instead of being made again; `false` by default. They then receive them in
    /// `NodeContext::arguments` and must not change what `encode` reads, which an earlier plan may still use.
    fn update(&self, _nodes: &[&dyn ShaderNode], _arguments: &NodeArguments) -> bool {
        false
    }
}

// MARK: Bridge

struct NodeTypeBridge<T> {
    node_type: T,
    host: ModuleHost,
    /// Both sides list `Capability::DISPLAY_NODE_STATE`.
    passes_state: bool,
    /// As registered.
    parameters: Vec<NodeParameter>,
}

/// The type's FlowNodeType, without the `title` and `parameters` that are read only at registration.
pub(crate) fn node_type_vtable<T: NodeType>(node_type: T, host: ModuleHost, passes_state: bool) -> FlowNodeType {
    unsafe extern "C" fn make<T: NodeType>(
        ctx: *mut c_void,
        arguments: FlowStr,
        sink: *const FlowNodeSink,
        error: *mut FlowError,
    ) -> i32 {
        let bridge = unsafe { &*ctx.cast::<NodeTypeBridge<T>>() };
        report(&bridge.host, error, || {
            if sink.is_null() {
                return Err(ModuleError::failed("no sink"));
            }
            let sink = unsafe { FlowNodeSink::read(sink) };
            let arguments = arguments_from_json(unsafe { bytes(arguments) }, &bridge.parameters)?;
            for node in bridge.node_type.make(&arguments)? {
                bridge.pass(node, &sink)?;
            }
            Ok(FLOW_OK)
        })
    }
    unsafe extern "C" fn update<T: NodeType>(
        ctx: *mut c_void,
        nodes: *const *mut c_void,
        count: u32,
        arguments: FlowStr,
    ) -> u8 {
        guard(0, || {
            let bridge = unsafe { &*ctx.cast::<NodeTypeBridge<T>>() };
            let Ok(arguments) = arguments_from_json(unsafe { bytes(arguments) }, &bridge.parameters) else { return 0 };
            // Flow passes the nodes `make` added, each a bridge.
            let nodes: Vec<&dyn ShaderNode> =
                unsafe { slice(nodes, count) }.iter().map(|node| unsafe { made_node(*node) }).collect();
            u8::from(bridge.node_type.update(&nodes, &arguments))
        })
    }
    let (parameters, graph) = (node_type.parameters(), node_type.graph());
    FlowNodeType {
        ctx: into_context(NodeTypeBridge { node_type, host, passes_state, parameters }),
        graph: if graph == NodeGraph::Frame { FLOW_NODE_GRAPH_FRAME } else { FLOW_NODE_GRAPH_DISPLAY },
        make: Some(make::<T>),
        // Flow asks only Display Graph types.
        update: if graph == NodeGraph::Display { Some(update::<T>) } else { None },
        destroy: Some(drop_context::<NodeTypeBridge<T>>),
        ..FlowNodeType::empty()
    }
}

impl<T: NodeType> NodeTypeBridge<T> {
    /// Adds `node` of an entry to `sink`, if of the type's graph, with Flow's message otherwise.
    fn pass(&self, node: EntryNode, sink: &FlowNodeSink) -> Result<(), ModuleError> {
        let incompatible = |what| ModuleError::new(ErrorCode::INCOMPATIBLE, format!("Flow cannot add {what} nodes"));
        let (graph, host, passes_state) = (self.node_type.graph(), self.host, self.passes_state);
        let node_graph = if matches!(node, EntryNode::Filter(_)) { NodeGraph::Frame } else { NodeGraph::Display };
        if node_graph != graph {
            return Err(ModuleError::failed(format!(
                "a {} node for a node type of the {}",
                node_graph.name(),
                graph.name()
            )));
        }
        let display = || sink.add_display_node.ok_or_else(|| incompatible("display"));
        let add_display = |add: unsafe extern "C" fn(_, _, _, _) -> _| {
            move |id, node, error| unsafe { add(sink.ctx, id, node, error) }
        };
        match node {
            EntryNode::Shader(node) => {
                pass_display_node(node, host, passes_state, self.parameters.clone(), add_display(display()?))
            }
            EntryNode::Sampler(node) => {
                pass_sampler_node(node, host, passes_state, self.parameters.clone(), add_display(display()?))
            }
            EntryNode::Filter(node) => {
                let add = sink.add_frame_node.ok_or_else(|| incompatible("frame"))?;
                pass_filter_node(node, host, |id, node, error| unsafe { add(sink.ctx, id, node, error) })
            }
        }
    }
}

// MARK: JSON

/// FlowNodeType.make's and update's `arguments`, for a type of `parameters`.
fn arguments_from_json(json: &[u8], parameters: &[NodeParameter]) -> Result<NodeArguments, ModuleError> {
    match serde_json::from_slice(json) {
        Ok(Value::Object(object)) => {
            Ok(typed_arguments(parameters, object.iter().map(|(name, value)| (name.clone(), value.into())).collect()))
        }
        _ => Err(ModuleError::failed("arguments: not a JSON object")),
    }
}

/// `arguments` read from JSON, where Flow writes a whole number as an integer, with each value of a `Number` parameter
/// that is not `integer` a `Double`, as the parameter holds it.
pub(crate) fn typed_arguments(parameters: &[NodeParameter], mut arguments: NodeArguments) -> NodeArguments {
    for parameter in parameters {
        if !matches!(parameter.kind, NodeParameterKind::Number { integer: false, .. }) {
            continue;
        }
        if let Some(value @ PropertyValue::Int(_)) = arguments.get_mut(&parameter.name) {
            *value = PropertyValue::Double(value.as_f64().unwrap_or_default());
        }
    }
    arguments
}

/// FlowNodeType.parameters. JSON has no infinity or NaN: a bound or default that is not finite is left out, which Flow
/// refuses by name.
pub(crate) fn parameters_json(parameters: &[NodeParameter]) -> String {
    let finite = |number: f64| number.is_finite().then_some(number);
    let objects: Vec<Value> = parameters
        .iter()
        .map(|parameter| {
            let mut object = json!({ "name": parameter.name, "title": parameter.title });
            match &parameter.default {
                PropertyValue::Double(value) if !value.is_finite() => {}
                default => object["default"] = default.into(),
            }
            match &parameter.kind {
                NodeParameterKind::Number { range, integer } => {
                    object["kind"] = if *integer { "integer" } else { "number" }.into();
                    if let Some(minimum) = finite(*range.start()) {
                        object["minimum"] = minimum.into();
                    }
                    if let Some(maximum) = finite(*range.end()) {
                        object["maximum"] = maximum.into();
                    }
                }
                NodeParameterKind::Bool => object["kind"] = "boolean".into(),
                NodeParameterKind::Choice(choices) => {
                    object["kind"] = "choice".into();
                    object["choices"] = json!(choices);
                }
            }
            object
        })
        .collect();
    Value::Array(objects).to_string()
}

/// `arguments` as Flow writes them.
#[cfg(feature = "testing")]
pub(crate) fn arguments_json(arguments: &NodeArguments) -> String {
    Value::Object(arguments.iter().map(|(name, value)| (name.clone(), value.into())).collect::<Map<_, _>>()).to_string()
}

/// Reads FlowNodeType.parameters as Flow does, with its messages; empty for none.
#[cfg(feature = "testing")]
pub(crate) fn parameters_from_json(json: &str) -> Result<Vec<NodeParameter>, ModuleError> {
    if json.is_empty() {
        return Ok(Vec::new());
    }
    let Ok(Value::Array(array)) = serde_json::from_str(json) else {
        return Err(ModuleError::failed("parameters: not a JSON array"));
    };
    array
        .iter()
        .enumerate()
        .map(|(index, element)| {
            let object = element
                .as_object()
                .ok_or_else(|| ModuleError::failed(format!("parameters: {index} is not an object")))?;
            parameter(object, index)
        })
        .collect()
}

#[cfg(feature = "testing")]
fn parameter(object: &Map<String, Value>, index: usize) -> Result<NodeParameter, ModuleError> {
    let name = Fields { object, what: format!("parameter {index}") }
        .get("name", "a string", Value::as_str)?
        .ok_or_else(|| ModuleError::failed(format!("parameter {index}: no name")))?
        .to_owned();
    let fields = Fields { object, what: format!("parameter {name}") };
    let title = fields.get("title", "a string", Value::as_str)?.ok_or_else(|| fields.error("no title"))?.to_owned();
    let (kind, default) = match fields.get("kind", "a string", Value::as_str)? {
        Some("boolean") => {
            let default = fields.get("default", "a boolean", Value::as_bool)?;
            (
                NodeParameterKind::Bool,
                PropertyValue::Bool(default.ok_or_else(|| fields.error("default is not a boolean"))?),
            )
        }
        Some("integer") => {
            let default = fields.get("default", "an integer", integer)?;
            let default = default.ok_or_else(|| fields.error("default is not an integer"))?;
            (NodeParameterKind::Number { range: fields.range()?, integer: true }, PropertyValue::Int(default))
        }
        Some("number") => {
            let default = fields.get("default", "a number", Value::as_f64)?;
            let default = default.ok_or_else(|| fields.error("default is not a number"))?;
            (NodeParameterKind::Number { range: fields.range()?, integer: false }, PropertyValue::Double(default))
        }
        Some("choice") => {
            let choices = fields.get("choices", "an array of strings", strings)?.unwrap_or_default();
            if choices.is_empty() {
                return Err(fields.error("no choices"));
            }
            let default = fields.get("default", "a string", Value::as_str)?;
            let default = default.ok_or_else(|| fields.error("default is not a string"))?.to_owned();
            (NodeParameterKind::Choice(choices), PropertyValue::String(default))
        }
        Some("file") => return Err(fields.error("kind file is not accepted: entries of a module's type hold no files")),
        Some(other) => return Err(fields.error(&format!("unknown kind {other}"))),
        None => return Err(fields.error("no kind")),
    };
    Ok(NodeParameter { name, title, kind, default })
}

#[cfg(feature = "testing")]
fn strings(value: &Value) -> Option<Vec<String>> {
    value.as_array()?.iter().map(|choice| choice.as_str().map(str::to_owned)).collect()
}

/// Typed reads of a parameter's keys, as Flow's: a missing key is `None`, one of another type (`null` too) an error.
#[cfg(feature = "testing")]
struct Fields<'a> {
    object: &'a Map<String, Value>,
    /// Starts each error, e.g. `parameter passes`.
    what: String,
}

#[cfg(feature = "testing")]
impl<'a> Fields<'a> {
    fn error(&self, message: &str) -> ModuleError {
        ModuleError::failed(format!("{}: {message}", self.what))
    }

    fn get<T>(
        &self,
        key: &str,
        kind: &str,
        cast: impl FnOnce(&'a Value) -> Option<T>,
    ) -> Result<Option<T>, ModuleError> {
        match self.object.get(key) {
            None => Ok(None),
            Some(value) => cast(value).map(Some).ok_or_else(|| self.error(&format!("{key} is not {kind}"))),
        }
    }

    /// Bounds as numbers, also of an integer: `parameters_problem` checks that they round within `i64`.
    fn range(&self) -> Result<RangeInclusive<f64>, ModuleError> {
        let (Some(minimum), Some(maximum)) =
            (self.get("minimum", "a number", Value::as_f64)?, self.get("maximum", "a number", Value::as_f64)?)
        else {
            return Err(self.error("no minimum or maximum"));
        };
        if minimum > maximum {
            return Err(self.error("minimum is above maximum"));
        }
        Ok(minimum..=maximum)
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

/// Why Flow refuses these parameters of the type `id` (`NodeType.parameterProblem`); `None` if it takes them.
#[cfg(feature = "testing")]
pub(crate) fn parameters_problem(parameters: &[NodeParameter], id: &str) -> Option<String> {
    let mut names: Vec<&str> = parameters.iter().map(|parameter| parameter.name.as_str()).collect();
    let named = |name| names.contains(&name);
    let (type_or_bypass, count) = (named("type") || named("bypass"), names.len());
    names.sort_unstable();
    names.dedup();
    if names.len() != count {
        return Some(format!("Node type {id} has parameters of the same name"));
    }
    if type_or_bypass {
        return Some(format!("Node type {id} has a parameter named type or bypass"));
    }
    let within = |bound: f64| within_i64(bound.round());
    for parameter in parameters {
        if let NodeParameterKind::Number { range, integer } = &parameter.kind {
            let (start, end) = (*range.start(), *range.end());
            if !start.is_finite() || !end.is_finite() || *integer && (!within(start) || !within(end)) {
                return Some(format!("Range of {id}.{} is not finite or not within Int", parameter.name));
            }
        }
        if normalize(parameter, &parameter.default).as_ref() != Some(&parameter.default) {
            return Some(format!("Default of {id}.{} does not normalize to itself", parameter.name));
        }
    }
    None
}

/// Whether the whole number `number` is an `i64`, as Swift's `Int(exactly:)`: within -2^63 ..< 2^63.
#[cfg(feature = "testing")]
fn within_i64(number: f64) -> bool {
    (-9_223_372_036_854_775_808.0..9_223_372_036_854_775_808.0).contains(&number)
}

/// `value` as an entry holds it, a number clamped and rounded per `kind`; `None` if not of `kind`.
#[cfg(feature = "testing")]
pub(crate) fn normalize(parameter: &NodeParameter, value: &PropertyValue) -> Option<PropertyValue> {
    match &parameter.kind {
        NodeParameterKind::Number { range, integer } => {
            let number = value.as_f64().filter(|number| number.is_finite())?;
            let clamped = number.clamp(*range.start(), *range.end());
            if !integer {
                return Some(PropertyValue::Double(clamped));
            }
            let rounded = clamped.round();
            within_i64(rounded).then_some(PropertyValue::Int(rounded as i64))
        }
        NodeParameterKind::Bool => matches!(value, PropertyValue::Bool(_)).then(|| value.clone()),
        NodeParameterKind::Choice(choices) => match value {
            PropertyValue::String(choice) if choices.contains(choice) => Some(value.clone()),
            _ => None,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parameters_read_as_written() {
        let parameters = vec![
            NodeParameter {
                name: "passes".into(),
                title: "Passes".into(),
                kind: NodeParameterKind::Number { range: 1.0..=3.0, integer: true },
                default: PropertyValue::Int(1),
            },
            NodeParameter {
                name: "gain".into(),
                title: "Gain".into(),
                kind: NodeParameterKind::Number { range: -0.5..=2.5, integer: false },
                default: PropertyValue::Double(0.25),
            },
            NodeParameter {
                name: "on".into(),
                title: "On".into(),
                kind: NodeParameterKind::Bool,
                default: PropertyValue::Bool(true),
            },
            NodeParameter {
                name: "label".into(),
                title: "Label".into(),
                kind: NodeParameterKind::Choice(vec!["a".into(), "b".into()]),
                default: PropertyValue::String("a".into()),
            },
        ];
        assert_eq!(parameters_from_json(&parameters_json(&parameters)), Ok(parameters));
        assert_eq!(parameters_from_json(""), Ok(Vec::new()));
    }

    /// Flow's checks and messages, as FlowExternalTests check of Flow.
    #[test]
    fn reading_fails_as_in_flow() {
        let cases = [
            ("{}", "parameters: not a JSON array"),
            ("[1]", "parameters: 0 is not an object"),
            (r#"[{"title": "X"}]"#, "parameter 0: no name"),
            (r#"[{"name": "x"}]"#, "parameter x: no title"),
            (r#"[{"name": "x", "title": "X"}]"#, "parameter x: no kind"),
            (
                r#"[{"name": "x", "title": "X", "kind": "file"}]"#,
                "parameter x: kind file is not accepted: entries of a module's type hold no files",
            ),
            (r#"[{"name": "x", "title": "X", "kind": "time"}]"#, "parameter x: unknown kind time"),
            (
                r#"[{"name": "x", "title": "X", "kind": "boolean", "default": 1}]"#,
                "parameter x: default is not a boolean",
            ),
            (
                r#"[{"name": "x", "title": "X", "kind": "integer", "default": 0.5}]"#,
                "parameter x: default is not an integer",
            ),
            (
                r#"[{"name": "x", "title": "X", "kind": "integer", "default": 0, "minimum": 0}]"#,
                "parameter x: no minimum or maximum",
            ),
            (
                r#"[{"name": "x", "title": "X", "kind": "number", "default": 0, "minimum": 2, "maximum": 1}]"#,
                "parameter x: minimum is above maximum",
            ),
            (
                r#"[{"name": "x", "title": "X", "kind": "choice", "default": "a", "choices": []}]"#,
                "parameter x: no choices",
            ),
            (
                r#"[{"name": "x", "title": "X", "kind": "choice", "choices": ["a"]}]"#,
                "parameter x: default is not a string",
            ),
        ];
        for (json, message) in cases {
            assert_eq!(parameters_from_json(json), Err(ModuleError::failed(message)), "{json}");
        }
    }

    /// Flow writes 2.0 as 2: a value of a `number` parameter reads as a `Double` all the same.
    #[test]
    fn arguments_read_numbers_by_kind() {
        let number = |name: &str, integer| NodeParameter {
            name: name.into(),
            title: name.into(),
            kind: NodeParameterKind::Number { range: 0.0..=3.0, integer },
            default: if integer { PropertyValue::Int(0) } else { PropertyValue::Double(0.0) },
        };
        let parameters = [number("passes", true), number("gain", false)];
        let arguments = arguments_from_json(br#"{"passes": 2, "gain": 2, "other": 2}"#, &parameters).unwrap();
        let expected = NodeArguments::from([
            ("passes".into(), PropertyValue::Int(2)),
            ("gain".into(), PropertyValue::Double(2.0)),
            ("other".into(), PropertyValue::Int(2)),
        ]);
        assert_eq!(arguments, expected);
        assert_eq!(arguments_from_json(b"[]", &parameters), Err(ModuleError::failed("arguments: not a JSON object")));
    }
}
