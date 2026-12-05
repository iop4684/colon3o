import Foundation
let cases: [(String, String)] = [
  ("許されないボクの生き様は", "Yurusarenai boku no iki sama ha"),
  ("普通に歳をとるコトすら", "Futsuu ni toshi wotoru koto sura"),
  ("とても不安だ どうしようか", "Totemo fuan da doushiyouka"),
  ("僕は君へ会いに行く", "boku ha kimi he ai ni iku"),
  ("花は咲く", "hana ha saku"),
  ("はじめまして", "ha jimemashite"),
]
for (text, written) in cases {
  let p = Romaji.pieces(written: written, for: text) ?? []
  print(text, "→", p.map(\.text).joined(separator: " "), "| own:", (Romaji.pieces(text) ?? []).map(\.text).joined(separator: " "))
}
