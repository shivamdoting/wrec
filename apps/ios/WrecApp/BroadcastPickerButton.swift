// Bridges Apple's RPSystemBroadcastPickerView so tapping Wrec's monochrome/red
// REC button triggers the 1-tap iOS "Start Broadcast" confirmation sheet pre-pinned
// to `ing.shivam.wrec.broadcast` — no hunting through Control Center.

import ReplayKit
import SwiftUI
import UIKit

struct BroadcastTriggerOverlay: UIViewRepresentable {
    let preferredExtension: String
    let includeMicrophone: Bool

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: .zero)
        picker.preferredExtension = preferredExtension
        picker.showsMicrophoneButton = includeMicrophone
        // Hide Apple's default white circle icon while keeping the underlying UIButton hittable.
        for sub in picker.subviews {
            if let btn = sub as? UIButton {
                btn.setImage(nil, for: .normal)
                btn.setTitle(nil, for: .normal)
                btn.backgroundColor = .clear
            }
        }
        picker.backgroundColor = .clear
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {
        uiView.preferredExtension = preferredExtension
        uiView.showsMicrophoneButton = includeMicrophone
        for sub in uiView.subviews {
            if let btn = sub as? UIButton {
                btn.frame = uiView.bounds
                btn.setImage(nil, for: .normal)
            }
        }
    }
}
