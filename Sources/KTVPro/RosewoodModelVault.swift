import CoreML
import Foundation

/// Public source-available stub for KTake's encrypted model vault (`KTM3`).
///
/// Proprietary `KTM3` vault keys and pre-trained encrypted model weights (`.ktm`) are
/// intentionally omitted from the public repository and distributed exclusively via
/// official GitHub Releases (https://github.com/rifflelin/ktake/releases).
///
/// When building from source for personal learning, you may point `ktmURL` to your own
/// unencrypted compiled CoreML bundle (`.mlmodelc`) — `loadCoreML` will load it directly.
enum RosewoodModelVault {
    static let tinyModelId = "ktake-roformer-v3-2k"
    static let mediumModelId = "ktake-roformer-medium-v2"
    private static let defaultModelId = tinyModelId

    internal static func reconstructMasterKey(
        modelIdData: Data,
        brandDigest: [UInt8] = KTakeBrand.canonicalDigest()
    ) -> [UInt8] {
        _ = modelIdData
        _ = brandDigest
        return [UInt8](repeating: 0, count: 32)
    }

    static func decryptArchiveData(from url: URL, expectedModelId: String = defaultModelId) throws -> Data {
        _ = url
        _ = expectedModelId
        throw AppFailure(
            message: "公开参考源码不包含加密模型密钥，请从官方 GitHub Releases 下载完整安装包，或提供自定义未加密 .mlmodelc 模型。"
        )
    }

    /// Loads an unencrypted `.mlmodelc` directory directly when supplied in source builds;
    /// encrypted `.ktm` vaults require the official prebuilt release binary.
    static func loadCoreML(
        from ktmURL: URL,
        expectedModelId: String = defaultModelId,
        allowGPU: Bool = true
    ) throws -> (model: MLModel, computeLabel: String) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let candidateDir: URL?
        if fm.fileExists(atPath: ktmURL.path, isDirectory: &isDir), isDir.boolValue {
            candidateDir = ktmURL
        } else {
            let sibling = ktmURL.deletingPathExtension().appendingPathExtension("mlmodelc")
            if fm.fileExists(atPath: sibling.path, isDirectory: &isDir), isDir.boolValue {
                candidateDir = sibling
            } else {
                candidateDir = nil
            }
        }

        guard let modelDir = candidateDir else {
            _ = try decryptArchiveData(from: ktmURL, expectedModelId: expectedModelId)
            throw AppFailure(message: "无法加载模型。")
        }

        let candidates: [(MLComputeUnits, String)] = allowGPU
            ? [(.cpuAndGPU, "Metal GPU"), (.cpuOnly, "CPU")]
            : [(.cpuOnly, "CPU")]
        var lastError: Error?
        for (units, name) in candidates {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = units
            do {
                let model = try MLModel(contentsOf: modelDir, configuration: cfg)
                return (model, name)
            } catch {
                lastError = error
            }
        }
        throw lastError ?? AppFailure(message: "无法加载本地 CoreML 模型。")
    }
}
