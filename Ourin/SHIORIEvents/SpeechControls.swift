import AppKit
import AVFoundation
import SwiftUI

enum SpeechRate {
    static let key = "OurinSpeechRateMultiplier"
    static let range = 0.5...2.0

    /// Do not override the native synthesizer’s default rate when unset.
    static func rate(for multiplier: Double) -> Float? {
        guard multiplier.isFinite, range.contains(multiplier), multiplier != 1 else { return nil }
        return min(AVSpeechUtteranceMaximumSpeechRate,
                   max(AVSpeechUtteranceMinimumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * Float(multiplier)))
    }
}

struct SpeechControls: View {
    @AppStorage(SpeechRate.key) private var rate = 1.0
    @AppStorage(DictationPalette.visibilityKey) private var paletteVisible = false

    @State private var draft = LocalSpeechSettings.load()
    @State private var active = LocalSpeechSettings.load()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(paletteVisible ? "音声認識パレットを閉じる" : "音声認識パレットを開く") {
                DictationPalette.shared.showPalette(!paletteVisible)
            }
            Text("音声合成").font(.headline)
            localSettings
            HStack {
                Text("読み上げ速度")
                Slider(value: $rate, in: SpeechRate.range, step: 0.1)
                    .frame(maxWidth: 220)
                    .accessibilityLabel("読み上げ速度")
                Text(String(format: "%.1f 倍", rate)).font(.body.monospacedDigit())
                Button("標準に戻す") { rate = 1.0 }.disabled(rate == 1)
            }
            Text("ゴーストが読み上げを指定した文章に適用します。音声ファイルの再生速度は変わりません。")
                .font(.caption).foregroundColor(.secondary)
        }
    }

    private var localSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("読み上げ先", selection: $draft.provider) {
                Text("macOS 標準").tag(LocalSpeechSettings.Provider.native)
                Text("OpenAI 互換（この Mac）").tag(LocalSpeechSettings.Provider.openAI)
                Text("Style-BERT-VITS2（この Mac）").tag(LocalSpeechSettings.Provider.styleBert)
            }
            .onChange(of: draft.provider) { provider in
                draft = provider == active.provider ? active : LocalSpeechSettings(provider: provider)
            }
            if active.provider != .native {
                let path = active.provider == .openAI ? "/v1/audio/speech" : "/voice"
                Text("現在の送信先　127.0.0.1:\(active.port)\(path)").font(.caption)
            }
            if draft.provider != .native {
                HStack {
                    Text("127.0.0.1")
                    TextField("ポート番号", text: $draft.port)
                        .frame(width: 110)
                }
                if draft.provider == .openAI {
                    TextField("モデル名", text: $draft.model)
                    TextField("声の名前", text: $draft.voice)
                } else {
                    TextField("モデル ID（整数）", text: $draft.model)
                    TextField("スタイル名", text: $draft.voice)
                }
                Text("この Mac 上のサーバーに読み上げ文（代替テキストを含む）、モデル、声またはスタイル、速度を送ります。外部へ転送しない信頼できるサーバーだけを指定してください。")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
                if draft.provider == .styleBert {
                    Text("文章は /voice の URL に含まれ、サーバー側のアクセスログに残る場合があります。")
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                }
                Text("ポート番号と各項目は必須です。WAV 形式のみ対応しています。")
                    .font(.caption).foregroundColor(.secondary)
            }
            HStack {
                Button("読み上げ先を適用") {
                    draft.apply()
                    active = LocalSpeechSettings.load()
                    draft = active
                }
                .disabled(draft == active || !draft.isValid)
                if draft != active {
                    Text("適用するまで送信先は変わりません。").font(.caption)
                }
            }
        }
    }
}
