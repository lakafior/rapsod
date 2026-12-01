import AudiobookshelfKit
import AVFoundation
import CoreMedia
import Foundation
import OSLog
import Speech

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Rapsod", category: "TextSync")

/// Rozpoznawanie mowy z czasami słów na tym Macu (etap 11): `DictationTranscriber` z ustawieniem
/// do długich nagrań. `SpeechTranscriber` nie ma polskiego (macOS 27), dyktowanie ma i podaje
/// czas każdego słowa. Działa w całości na urządzeniu; zasoby języka instaluje system
/// (`AssetInventory`), raz. Próba: 13 h nagrania w niecałe 10 minut.
enum SpeechTranscription {
    static let engine = "apple-dictation"

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Język rozpoznawania dla książki: pierwszy rozpoznany z kolejnych kandydatów (język
    /// z EPUB-a, pole „Język” pozycji), dopasowany do języków dyktowania.
    static func locale(for candidates: [String?]) async -> Locale? {
        let supported = await DictationTranscriber.supportedLocales
        for raw in candidates.compactMap({ $0?.trimmingCharacters(in: .whitespaces) }) where !raw.isEmpty {
            guard let code = languageCode(raw) else { continue }
            let matching = supported.filter { $0.language.languageCode?.identifier == code }
            if matching.isEmpty { continue }
            // Wariant „rodzimy” (pl-PL, de-DE), z regionem tego Maca, najczęstszy dla języka (en-US,
            // a nie pierwszy z listy, np. en-ZA), w ostateczności pierwszy.
            let native = matching.first { $0.region?.identifier.lowercased() == code }
            let local = matching.first { $0.region == Locale.current.region }
            let common = defaultRegions[code].flatMap { region in matching.first { $0.region?.identifier == region } }
            return native ?? local ?? common ?? matching[0]
        }
        return nil
    }

    private static let defaultRegions: [String: String] = [
        "en": "US", "pt": "PT", "es": "ES", "zh": "CN", "ar": "SA", "sv": "SE", "cs": "CZ", "uk": "UA", "da": "DK", "ja": "JP", "ko": "KR",
    ]

    private static let names: [String: String] = [
        "polski": "pl", "polish": "pl", "pol": "pl", "english": "en", "angielski": "en", "eng": "en",
        "german": "de", "deutsch": "de", "niemiecki": "de", "deu": "de", "ger": "de",
        "french": "fr", "français": "fr", "francuski": "fr", "fra": "fr", "fre": "fr",
        "spanish": "es", "español": "es", "hiszpański": "es", "spa": "es",
        "italian": "it", "italiano": "it", "włoski": "it", "ita": "it",
        "russian": "ru", "rosyjski": "ru", "rus": "ru", "ukrainian": "uk", "ukraiński": "uk", "ukr": "uk",
        "czech": "cs", "czeski": "cs", "ces": "cs", "cze": "cs", "portuguese": "pt", "portugalski": "pt", "por": "pt",
        "dutch": "nl", "niderlandzki": "nl", "nld": "nl", "swedish": "sv", "szwedzki": "sv", "swe": "sv",
    ]

    private static func languageCode(_ raw: String) -> String? {
        let lower = raw.lowercased()
        if let code = names[lower] { return code }
        let code = Locale(identifier: lower.replacingOccurrences(of: "_", with: "-")).language.languageCode?.identifier
        return code.flatMap { $0.count == 2 ? $0 : names[$0] }
    }

    static func displayName(_ locale: Locale) -> String {
        Locale(identifier: "pl").localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }

    /// Zasoby języka (model systemowy). `true`, gdy trzeba było je pobrać.
    @discardableResult
    static func installAssets(locale: Locale) async throws -> Bool {
        let transcriber = DictationTranscriber(locale: locale, preset: .timeIndexedLongDictation)
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else { return false }
        try await request.downloadAndInstall()
        return true
    }

    /// Słowa jednego pliku z czasem przesuniętym o `offset` (początek pliku w książce).
    /// `progress` dostaje ułamek pliku 0…1.
    static func transcribe(file url: URL, locale: Locale, offset: Double, duration: Double,
                           progress: @escaping @Sendable (Double) -> Void) async throws -> [TextSync.Word] {
        let transcriber = DictationTranscriber(locale: locale, preset: .timeIndexedLongDictation)
        // Plik nadpisany w trakcie (osadzanie metadanych, scalanie do M4B — serwer kopiuje nowy plik
        // w miejsce starego) psuje odczyt; bez tego porównania użytkownik dostałby tylko surowy
        // kod błędu po kilku minutach pracy.
        let before = FileStamp(url)
        let changed = Failure(message: "Plik „\(url.lastPathComponent)” zmienił się w trakcie rozpoznawania mowy (np. przez osadzanie metadanych albo scalanie do M4B). Uruchom synchronizację ponownie, gdy zmiana się skończy.")
        do {
            let words = try await transcribeUnchecked(file: url, transcriber: transcriber, offset: offset, duration: duration, progress: progress)
            if FileStamp(url) != before { throw changed }
            return words
        } catch let failure as Failure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if FileStamp(url) != before { throw changed }
            let ns = error as NSError
            if ns.domain == NSOSStatusErrorDomain {
                throw Failure(message: "Odczyt nagrania „\(url.lastPathComponent)” przerwał się (kod \(ns.code)\(ns.code == -39 ? ", nieoczekiwany koniec pliku" : "")). Spróbuj ponownie; jeśli błąd wraca, plik może być uszkodzony.")
            }
            throw error
        }
    }

    /// Rozmiar i czas zmiany pliku — do wykrycia nadpisania w trakcie rozpoznawania.
    private struct FileStamp: Equatable {
        let size: Int?
        let modified: Date?

        init(_ url: URL) {
            // `FileManager`, nie `URL.resourceValues` — te ostatnie NSURL trzyma w pamięci podręcznej.
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
            size = (attributes?[.size] as? NSNumber)?.intValue
            modified = attributes?[.modificationDate] as? Date
        }
    }

    private static func transcribeUnchecked(file url: URL, transcriber: DictationTranscriber, offset: Double, duration: Double,
                                            progress: @escaping @Sendable (Double) -> Void) async throws -> [TextSync.Word] {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw Failure(message: "System nie odczyta pliku „\(url.lastPathComponent)” (\(url.pathExtension.uppercased())). Rozpoznawanie mowy obsługuje formaty AVFoundation: M4B, M4A, MP3, AAC, FLAC, WAV, AIFF.")
        }
        // Nagranie podajemy sami, buforami do zadeklarowanej długości pliku. `SpeechAnalyzer(inputAudioFile:)`
        // czyta plik po swojemu i na plikach M4B zapisanych przez ffmpeg (osadzanie metadanych na serwerze)
        // kończył całą pracę błędem -39 (eofErr) kilka minut przed końcem nagrania.
        let analyzer: SpeechAnalyzer
        let feed: AudioFeed?
        if let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]),
           let made = AudioFeed(file: file, format: format) {
            analyzer = SpeechAnalyzer(modules: [transcriber])
            feed = made
            try await analyzer.start(inputSequence: made.stream())
        } else {
            analyzer = try await SpeechAnalyzer(inputAudioFile: file, modules: [transcriber], finishAfterFile: true)
            feed = nil
        }
        let finishing = feed.map { _ in Task { try await analyzer.finalizeAndFinishThroughEndOfInput() } }
        return try await withTaskCancellationHandler {
            defer { finishing?.cancel() }
            var words: [TextSync.Word] = []
            for try await result in transcriber.results where result.isFinal {
                try Task.checkCancellation()
                var last = 0.0
                for run in result.text.runs {
                    guard let range = run.audioTimeRange else { continue }
                    let text = String(result.text[run.range].characters).trimmingCharacters(in: .whitespaces)
                    if text.isEmpty { continue }
                    words.append(.init(text: text, start: offset + range.start.seconds, end: offset + range.end.seconds))
                    last = range.end.seconds
                }
                if duration > 0, last > 0 { progress(min(1, last / duration)) }
            }
            try Task.checkCancellation()
            try await finishing?.value
            if let error = feed?.error { throw error }
            return words
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }
}

/// Nagranie dla `SpeechAnalyzer` w formacie, którego chce rozpoznawanie, buforami na żądanie
/// (analizator pobiera kolejny, gdy skończy poprzedni — w pamięci jest jeden bufor, nie 11 h audio).
/// Czyta dokładnie do `file.length`, bez prośby o dane za końcem pliku.
/// `@unchecked Sendable`: używane tylko z sekwencji wejścia, którą analizator czyta po kolei.
private final class AudioFeed: @unchecked Sendable {
    private let file: AVAudioFile
    private let converter: AVAudioConverter
    private let source: AVAudioPCMBuffer
    private let format: AVAudioFormat
    private static let chunk: AVAudioFrameCount = 1 << 16
    /// Błąd odczytu albo konwersji; sekwencja wtedy się kończy, a `transcribe` go zgłasza.
    private(set) var error: Error?

    init?(file: AVAudioFile, format: AVAudioFormat) {
        guard let converter = AVAudioConverter(from: file.processingFormat, to: format),
              let source = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: Self.chunk) else { return nil }
        self.file = file
        self.converter = converter
        self.source = source
        self.format = format
    }

    func stream() -> AsyncStream<AnalyzerInput> {
        AsyncStream(unfolding: { [self] in next() })
    }

    private func next() -> AnalyzerInput? {
        guard error == nil, !Task.isCancelled, file.framePosition < file.length else { return nil }
        let want = AVAudioFrameCount(min(Int64(Self.chunk), file.length - file.framePosition))
        do {
            try file.read(into: source, frameCount: want)
        } catch let failure as NSError where failure.domain == NSOSStatusErrorDomain && failure.code == -39 {
            // Plik krótszy niż zapisana w nim długość (spotykane w M4B zapisanych przez ffmpeg)
            // — to koniec nagrania, nie błąd. Nadpisanie pliku w trakcie wyłapuje `transcribe`.
            logger.info("Koniec pliku \(self.file.framePosition) z \(self.file.length) ramek — dalej nie ma dźwięku")
            return nil
        } catch {
            self.error = error
            return nil
        }
        guard source.frameLength > 0 else { return nil }
        let capacity = AVAudioFrameCount(Double(source.frameLength) * format.sampleRate / file.processingFormat.sampleRate) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var given = false
        var failure: NSError?
        let source = self.source
        converter.convert(to: output, error: &failure) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return source
        }
        if let failure {
            error = failure
            return nil
        }
        return AnalyzerInput(buffer: output)
    }
}

/// Transkrypcje plików audio w pamięci podręcznej aplikacji — to 99% czasu synchronizacji,
/// a wyrównanie trwa sekundę, więc ponowna synchronizacja (np. po wymianie e-booka albo nowej
/// wersji wyrównania) nie słucha nagrania od nowa. Klucz: język, `ino` i rozmiar pliku.
enum TranscriptCache {
    private static var folder: URL {
        URL.cachesDirectory.appending(path: Bundle.main.bundleIdentifier ?? "Rapsod").appending(path: "TextSync", directoryHint: .isDirectory)
    }

    private static func url(locale: Locale, ino: String, size: Double) -> URL {
        folder.appending(path: "\(locale.identifier)-\(ino)-\(Int(size)).tsv")
    }

    /// Słowa zapisane z czasem względem początku pliku.
    static func load(locale: Locale, ino: String, size: Double, offset: Double) -> [TextSync.Word]? {
        guard let text = try? String(contentsOf: url(locale: locale, ino: ino, size: size), encoding: .utf8) else { return nil }
        var words: [TextSync.Word] = []
        for line in text.split(separator: "\n") {
            let p = line.split(separator: "\t", maxSplits: 2)
            guard p.count == 3, let a = Double(p[0]), let b = Double(p[1]) else { return nil }
            words.append(.init(text: String(p[2]), start: offset + a, end: offset + b))
        }
        return words
    }

    static func save(_ words: [TextSync.Word], locale: Locale, ino: String, size: Double, offset: Double) {
        let text = words.map { String(format: "%.3f\t%.3f\t", $0.start - offset, $0.end - offset) + $0.text.replacingOccurrences(of: "\n", with: " ") }.joined(separator: "\n")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? text.write(to: url(locale: locale, ino: ino, size: size), atomically: true, encoding: .utf8)
    }
}
