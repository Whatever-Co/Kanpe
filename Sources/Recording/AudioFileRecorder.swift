import AVFoundation
import os

private let log = Logger(subsystem: "co.whatever.Kanpe", category: "AudioFileRecorder")

/// 音源のバッファをそのままの形式で AAC (.m4a) に書き出す。
/// 書き込みは専用キューで行う（呼び出し元はリアルタイム音声スレッド）。
/// 途中で入力形式が変わったら（デバイス切替など）、`name-2.m4a` のように新しいファイルに分ける。
final class AudioFileRecorder {
    private let folder: URL
    private let name: String
    private let queue: DispatchQueue
    private var file: AVAudioFile?
    private var fileFormat: AVAudioFormat?
    private var part = 0
    /// finish 後に届いたバッファで新しいファイルを開かないための印（音源の停止は非同期なので遅れて届く）。
    private var closed = false
    /// 開けない・書けないときに 1 度だけ呼ぶ（書き込みキューから）。録音が失われていることを画面に出すため。
    var onError: ((String) -> Void)?
    private var reported = false
    private var lastOpenFailure = Date.distantPast
    /// 今のファイルの音声が始まった時刻と、書いたフレーム数（書き込みキューで読み書きする）。
    private var partStart: ContinuousClock.Instant?
    private var writtenFrames: Int64 = 0
    /// ファイルの長さが実時間よりこれ以上短くなったら途切れとみなし、無音で埋める。
    private static let gapThreshold: TimeInterval = 1
    /// これより長い途切れ（スリープなど）は埋めずに新しいファイルに分ける。
    private static let longGap: TimeInterval = 60

    init(folder: URL, name: String) {
        self.folder = folder
        self.name = name
        self.queue = DispatchQueue(label: "co.whatever.Kanpe.recorder.\(name)")
    }

    /// バッファはコピーしてから書き込みキューに渡す（呼び出し元が再利用しうるため）。
    /// `silent`：中身を無音にして書く（ミュート中）。飛ばすとファイルの時間が縮み、
    /// 再文字起こしの時刻がずれるので、長さだけは保つ。
    func append(_ buffer: AVAudioPCMBuffer, silent: Bool = false) {
        guard let copy = Self.copy(buffer) else { return }
        if silent {
            for audio in UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList) {
                if let data = audio.mData { memset(data, 0, Int(audio.mDataByteSize)) }
            }
        }
        let arrival = ContinuousClock.now
        queue.async { [self] in
            fillGap(before: copy, arrivedAt: arrival)
            write(copy)
        }
    }

    /// 書き込み待ちを流しきってファイルを閉じる。閉じ終わるまで待つ：m4a は閉じるときに目次（moov）を
    /// 書くので、閉じる前にプロセスが終わると再生できないファイルが残る（2026-10-21 に実際に起きた）。
    func finish() {
        queue.sync {
            closed = true
            file = nil
            fileFormat = nil
        }
    }

    /// 音源の立て直しで途切れた分を埋める。飛ばすとファイルの時間が縮み、再文字起こしの時刻がずれる。
    private func fillGap(before buffer: AVAudioPCMBuffer, arrivedAt arrival: ContinuousClock.Instant) {
        // 形式が変わったときは新しいファイルになり、時刻はその作成日時で合う。
        guard let file, fileFormat == buffer.format else { return }
        let rate = buffer.format.sampleRate
        let start = partStart ?? arrival - .seconds(Double(buffer.frameLength) / rate)
        partStart = start
        // 前のバッファとの間隔ではなく全体の長さで比べる：遅れてまとめて届いただけの音声で、ずれが積もらない。
        let gap = (arrival - start) / .seconds(1) - Double(writtenFrames + Int64(buffer.frameLength)) / rate
        guard gap > Self.gapThreshold else { return }
        guard gap < Self.longGap else {
            openFile(for: buffer.format)
            return
        }
        guard let silence = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: AVAudioFrameCount(rate)) else {
            return
        }
        silence.frameLength = silence.frameCapacity
        for audio in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
            if let data = audio.mData { memset(data, 0, Int(audio.mDataByteSize)) }
        }
        var remaining = AVAudioFrameCount(gap * rate)
        do {
            while remaining > 0 {
                silence.frameLength = min(remaining, silence.frameCapacity)
                try file.write(from: silence)
                remaining -= silence.frameLength
                writtenFrames += Int64(silence.frameLength)
            }
            log.info("[\(self.name, privacy: .public)] filled \(gap, privacy: .public) s of missing audio with silence")
        } catch {
            report("書き込み失敗: \(error.localizedDescription)")
        }
    }

    private func write(_ buffer: AVAudioPCMBuffer) {
        guard !closed else { return }
        // 開けなかったときは 5 秒おきに開き直す（毎バッファだとログとファイル名が埋まる）。
        if fileFormat != buffer.format || (file == nil && Date().timeIntervalSince(lastOpenFailure) >= 5) {
            openFile(for: buffer.format)
        }
        guard let file else { return }
        do {
            try file.write(from: buffer)
            writtenFrames += Int64(buffer.frameLength)
        } catch {
            report("書き込み失敗: \(error.localizedDescription)")
        }
    }

    private func openFile(for format: AVAudioFormat) {
        let next = part + 1
        let filename = next == 1 ? "\(name).m4a" : "\(name)-\(next).m4a"
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
        ]
        do {
            file = try AVAudioFile(
                forWriting: folder.appendingPathComponent(filename),
                settings: settings,
                commonFormat: format.commonFormat,
                interleaved: format.isInterleaved
            )
            fileFormat = format
            part = next
            partStart = nil
            writtenFrames = 0
        } catch {
            report("\(filename) を開けない: \(error.localizedDescription)")
            file = nil
            fileFormat = format
            lastOpenFailure = Date()
        }
    }

    private func report(_ message: String) {
        log.error("[\(self.name, privacy: .public)] \(message, privacy: .public)")
        guard !reported else { return }
        reported = true
        onError?("録音 \(name): \(message)")
    }

    private static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            return nil
        }
        copy.frameLength = buffer.frameLength
        let src = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
        let dst = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for index in 0..<min(src.count, dst.count) {
            if let s = src[index].mData, let d = dst[index].mData {
                memcpy(d, s, Int(src[index].mDataByteSize))
            }
            dst[index].mDataByteSize = src[index].mDataByteSize
        }
        return copy
    }
}
