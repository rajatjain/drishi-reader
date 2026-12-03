import AppKit
import SwiftUI

struct CustomMarkupColorPicker: View {
  @ViewState private var hue: Double
  @ViewState private var saturation: Double
  @ViewState private var brightness: Double
  let cancel: () -> Void
  let apply: (NSColor) -> Void

  init(color: NSColor, cancel: @escaping () -> Void, apply: @escaping (NSColor) -> Void) {
    let rgb = color.usingColorSpace(.sRGB) ?? .black
    _hue = ViewState(initialValue: rgb.hueComponent)
    _saturation = ViewState(initialValue: rgb.saturationComponent)
    _brightness = ViewState(initialValue: rgb.brightnessComponent)
    self.cancel = cancel
    self.apply = apply
  }

  var body: some View {
    let chosen = NSColor(hue: hue, saturation: saturation, brightness: brightness, alpha: 1)
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("Custom color").font(.headline)
        Spacer()
        Circle().fill(Color(nsColor: chosen)).overlay(Circle().stroke(.secondary, lineWidth: 0.5))
          .frame(width: 26, height: 26)
      }
      Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
        channel("Hue", $hue, max: 360, unit: "°")
        channel("Saturation", $saturation, max: 100, unit: "%")
        channel("Brightness", $brightness, max: 100, unit: "%")
      }
      HStack {
        Spacer()
        Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
        Button("Apply") { apply(chosen) }.keyboardShortcut(.defaultAction)
      }.font(Font(InterfaceFont.action))
    }.font(Font(InterfaceFont.body)).padding(14).frame(width: 290)
  }

  private func channel(_ name: String, _ value: Binding<Double>, max: Double, unit: String) -> some View {
    GridRow {
      Text(name)
      Slider(value: value, in: 0...1).accessibilityLabel(name)
      Text("\(Int((value.wrappedValue * max).rounded()))\(unit)")
        .monospacedDigit().foregroundStyle(.secondary).frame(width: 37, alignment: .trailing)
    }
  }
}
