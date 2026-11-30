import SwiftUI
import SmartPinyinCore

/// Interactive visual keyboard cheat sheet for official 小鹤双拼 (Xiaohe Shuangpin).
public struct XiaoheCheatSheetView: View {
    @State private var samplePinyin: String = "shuang"

    public init() {}

    private var highlightedKeys: (initial: String?, finalKey: String?, encoded: String?) {
        let norm = PinyinTable.normalizeSyllable(samplePinyin.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let code = XiaoheDecoder.encodeSyllable(norm), code.count == 2 else {
            return (nil, nil, nil)
        }
        let chars = Array(code.uppercased())
        return (String(chars[0]), String(chars[1]), code)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("小鹤双拼键位图")
                        .font(.title3.bold())
                    Text("任意音节均由 2 键组成：声母键 + 韵母键（蓝色为韵母，橙色为翘舌声母 U=sh / I=ch / V=zh）")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                HStack(spacing: 8) {
                    Text("查编码：")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    TextField("输入全拼音节如 shuang", text: $samplePinyin)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 140)
                    if let enc = highlightedKeys.encoded {
                        Text("→ \(enc)")
                            .font(.system(size: 14, weight: .bold, design: .monospaced))
                            .foregroundColor(.accentColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.12)))
                    } else {
                        Text("请输入合法音节")
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                }
            }

            VStack(spacing: 8) {
                ForEach(Array(XiaoheDecoder.keyboardRows.enumerated()), id: \.offset) { rowIdx, row in
                    HStack(spacing: 6) {
                        ForEach(row) { hint in
                            keyTile(hint)
                        }
                    }
                    .padding(.leading, CGFloat(rowIdx) * 18)
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(NSColor.controlBackgroundColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1)
                    )
            )

            // Zero-initial rules card
            HStack(spacing: 16) {
                Label("零声母规则：", systemImage: "info.circle.fill")
                    .font(.caption.bold())
                    .foregroundColor(.accentColor)
                Text("单字母双写：a→aa  e→ee  o→oo")
                    .font(.caption.monospaced())
                Text("双字母不变：ai  an  ao  ei  en  er  ou")
                    .font(.caption.monospaced())
                Text("三字母首+韵：ang→ah  eng→eg")
                    .font(.caption.monospaced())
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.08)))
        }
    }

    @ViewBuilder
    private func keyTile(_ hint: XiaoheDecoder.KeyHint) -> some View {
        let hl = highlightedKeys
        let isIniHit = hl.initial == hint.key
        let isFinHit = hl.finalKey == hint.key
        let isHit = isIniHit || isFinHit

        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(hint.key)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundColor(isHit ? .white : .primary)
                Spacer(minLength: 2)
                if let ini = hint.initial {
                    Text(ini)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(isHit ? .yellow : Color(red: 0.94, green: 0.34, blue: 0.14))
                }
            }
            Spacer(minLength: 0)
            ForEach(hint.finals, id: \.self) { fin in
                Text(fin)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(isHit ? .white.opacity(0.95) : Color(red: 0.09, green: 0.45, blue: 0.94))
                    .lineLimit(1)
            }
        }
        .padding(6)
        .frame(width: 60, height: 54, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHit ? Color.accentColor : Color(NSColor.windowBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(isHit ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: isHit ? 1.5 : 1)
                )
        )
    }
}
