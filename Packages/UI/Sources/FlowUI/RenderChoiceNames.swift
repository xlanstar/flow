import FlowPlayerAPI
import SwiftUI

/// Names of the Video page's choices (`render.*`, `video.sync`) for pickers; module node ids and curve names show as they
/// are, as in `settings.json`.
enum RenderChoiceNames {
    static func scaler(_ id: String) -> Text {
        switch id {
        case "auto": Text("Automatic", bundle: #bundle)
        case "bilinear": Text("Bilinear", bundle: #bundle)
        default: Text(verbatim: id)
        }
    }

    static func light(_ light: ScaleLight) -> Text {
        switch light {
        case .auto: Text("Automatic", bundle: #bundle)
        case .linear: Text("Linear", bundle: #bundle)
        case .sigmoid: Text("Sigmoid", bundle: #bundle)
        case .gamma: Text("Gamma", bundle: #bundle)
        }
    }

    static func toneMapper(_ id: String) -> Text {
        switch id {
        case "auto": Text("Automatic", bundle: #bundle)
        case "system": Text("System", bundle: #bundle)
        case "bt2390": Text(verbatim: "BT.2390")
        default: Text(verbatim: id)
        }
    }

    static func ditherer(_ id: String) -> Text {
        switch id {
        case "auto": Text("Automatic", bundle: #bundle)
        case "no": Text("Off", bundle: #bundle)
        case "ordered": Text("Ordered", bundle: #bundle)
        default: Text(verbatim: id)
        }
    }

    static func sync(_ sync: VideoSync) -> Text {
        switch sync {
        case .displayResample: Text("Display Resample", bundle: #bundle)
        case .audio: Text("Audio", bundle: #bundle)
        }
    }
}
