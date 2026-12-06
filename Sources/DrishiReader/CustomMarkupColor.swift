import AppKit
import SwiftUI

struct CustomMarkupColorPicker: View {
  @ViewState private var hue: Double
  @ViewState private var saturation: Double
  @ViewState private var brightness: Double
  @ViewState private var hex: String
  let cancel: () -> Void
  let apply: (NSColor) -> Void

  init(color: NSColor, cancel: @escaping () -> Void, apply: @escaping (NSColor) -> Void) {
    let rgb = color.usingColorSpace(.sRGB) ?? .black
    _hue = ViewState(initialValue: rgb.hueComponent)
    _saturation = ViewState(initialValue: rgb.saturationComponent)
    _brightness = ViewState(initialValue: rgb.brightnessComponent)
    _hex = ViewState(initialValue: Self.hexString(rgb))
    self.cancel = cancel
    self.apply = apply
  }

  private var chosen: NSColor {
    NSColor(colorSpace: .sRGB, hue: hue, saturation: saturation, brightness: brightness, alpha: 1)
  }
  private static func hexString(_ color: NSColor) -> String {
    let bytes = [color.redComponent, color.greenComponent, color.blueComponent].map {
      Int((min(1, max(0, $0)) * 255).rounded())
    }
    return String(format: "#%02X%02X%02X", bytes[0], bytes[1], bytes[2])
  }
  static func parseHex(_ input: String) -> NSColor? {
    let digits = input.hasPrefix("#") ? String(input.dropFirst()) : input
    guard digits.utf8.count == 6, digits.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
    return color(digits)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Custom color").font(.headline)
      ZStack {
        let radius = 76.0
        let angle = hue * 2 * Double.pi
        Circle().strokeBorder(AngularGradient(colors: (0...12).map {
          Color(hue: Double($0)/12, saturation: 1, brightness: 1)
        }, center: .center), lineWidth: 16)
          .contentShape(Circle().inset(by: 8).stroke(lineWidth: 16))
          .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
            let point = drag.location
            let turns = atan2(point.y - 84, point.x - 84) / (2 * Double.pi)
            hue = turns < 0 ? turns + 1 : turns
            hex = Self.hexString(chosen)
          })
          .accessibilityRepresentation { channel("Hue", $hue) }
        marker.offset(x: radius * cos(angle), y: radius * sin(angle))
        ZStack {
          Rectangle().fill(LinearGradient(colors: [.white, Color(hue: hue, saturation: 1, brightness: 1)],
                                          startPoint: .leading, endPoint: .trailing))
          Rectangle().fill(LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom))
          marker.offset(x: (saturation - 0.5) * 88, y: (0.5 - brightness) * 88)
        }.frame(width: 88, height: 88).contentShape(Rectangle())
          .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
            saturation = min(1, max(0, drag.location.x / 88))
            brightness = 1 - min(1, max(0, drag.location.y / 88))
            hex = Self.hexString(chosen)
          })
          .accessibilityRepresentation {
            VStack { channel("Saturation", $saturation); channel("Brightness", $brightness) }
          }
      }.frame(width: 168, height: 168).frame(maxWidth: .infinity)
      Divider()
      HStack {
        Circle().fill(Color(nsColor: chosen)).overlay(Circle().stroke(.secondary, lineWidth: 0.5))
          .frame(width: 20, height: 20).accessibilityHidden(true)
        TextField("#RRGGBB", text: Binding(get: { hex }, set: { input in
          hex = input
          if let rgb = Self.parseHex(input) {
            if rgb.saturationComponent > 0 { hue = rgb.hueComponent }
            saturation = rgb.saturationComponent
            brightness = rgb.brightnessComponent
          }
        })).monospacedDigit().accessibilityLabel("Hex color")
        Button("Apply") { apply(chosen) }.keyboardShortcut(.defaultAction)
          .disabled(Self.parseHex(hex) == nil)
      }
    }.font(Font(InterfaceFont.body)).padding(12).frame(width: 222).onExitCommand(perform: cancel)
  }
  private var marker: some View {
    Circle().strokeBorder(.white, lineWidth: 2)
      .overlay(Circle().strokeBorder(.black.opacity(0.65), lineWidth: 0.75))
      .frame(width: 13, height: 13).allowsHitTesting(false).accessibilityHidden(true)
  }
  private func channel(_ label: String, _ value: Binding<Double>) -> some View {
    Slider(value: Binding(get: { value.wrappedValue }, set: {
      value.wrappedValue = $0
      hex = Self.hexString(chosen)
    }), in: 0...1).accessibilityLabel(label)
  }
}
