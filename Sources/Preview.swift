import AVFoundation
import SwiftUI
import UIKit

enum Guide: String, CaseIterable {
    case full = "4:3", hd = "16:9", scope = "2.39:1"
    var ratio: CGFloat {
        switch self {
        case .full: return 4.0 / 3.0
        case .hd: return 16.0 / 9.0
        case .scope: return 2.39
        }
    }
}

struct Preview: UIViewRepresentable {
    let camera: Camera
    let guide: Guide
    let ready: Bool

    func makeUIView(context: Context) -> Finder {
        let view = Finder()
        view.camera = camera
        view.preview.videoGravity = .resizeAspect
        view.preview.session = camera.session
        return view
    }

    func updateUIView(_ uiView: Finder, context: Context) {
        uiView.guide = guide
        uiView.setNeedsLayout()
    }

    final class Finder: UIView {
        weak var camera: Camera?
        var guide = Guide.full
        private let lines = CAShapeLayer()
        private let target = CAShapeLayer()
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        override init(frame: CGRect) {
            super.init(frame: frame)
            lines.strokeColor = UIColor.white.withAlphaComponent(0.65).cgColor
            lines.fillColor = UIColor.clear.cgColor
            target.strokeColor = UIColor.systemYellow.cgColor
            target.fillColor = UIColor.clear.cgColor
            target.lineWidth = 2
            target.opacity = 0
            layer.addSublayer(lines)
            layer.addSublayer(target)
            addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { return nil }

        private var gate: CGRect {
            AVMakeRect(aspectRatio: CGSize(width: 4, height: 3), insideRect: bounds)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let orientation = window?.windowScene?.interfaceOrientation else { return }
            let angle: CGFloat = orientation == .landscapeLeft ? 180 : 0
            if let connection = preview.connection, connection.isVideoRotationAngleSupported(angle),
               connection.videoRotationAngle != angle {
                connection.videoRotationAngle = angle
            }
            camera?.setRotation(angle)
            let rect = AVMakeRect(aspectRatio: CGSize(width: guide.ratio, height: 1), insideRect: gate)
            lines.path = guide == .full ? nil : UIBezierPath(rect: rect.insetBy(dx: 1, dy: 1)).cgPath
        }

        @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
            let point = recognizer.location(in: self)
            guard gate.contains(point), camera?.levels.hasTap == true else { return }
            camera?.tap(preview.captureDevicePointConverted(fromLayerPoint: point))
            target.path = UIBezierPath(rect: CGRect(x: point.x - 19, y: point.y - 19,
                                                    width: 38, height: 38)).cgPath
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.duration = 1.2
            target.add(fade, forKey: "tap")
        }
    }
}
