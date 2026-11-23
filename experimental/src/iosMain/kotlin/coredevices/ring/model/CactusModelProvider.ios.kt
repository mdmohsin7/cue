package coredevices.ring.model

import coredevices.util.models.modelsDirectory
import kotlinx.io.files.Path
import kotlinx.io.files.SystemFileSystem
import platform.Foundation.NSFileManager

actual class CactusModelProvider actual constructor() : coredevices.util.transcription.CactusModelPathProvider {
    private val modelsDir: String by lazy { modelsDirectory() }

    actual override suspend fun getSTTModelPath(modelName: String, version: String): String =
        throw UnsupportedOperationException("Legacy model downloads are unavailable")

    actual override suspend fun getLMModelPath(): String =
        throw UnsupportedOperationException("Legacy model downloads are unavailable")

    actual override fun isModelDownloaded(modelName: String): Boolean {
        val configPath = Path("$modelsDir/$modelName", "config.txt")
        return SystemFileSystem.exists(configPath)
    }

    actual override fun getDownloadedModels(): List<String> {
        val dir = Path(modelsDir)
        if (!SystemFileSystem.exists(dir)) return emptyList()
        return SystemFileSystem.list(dir)
            .filter { SystemFileSystem.exists(Path(it.toString(), "config.txt")) }
            .map { it.name }
    }

    actual override fun getIncompatibleModels(): List<String> = getDownloadedModels()

    actual override fun deleteModel(modelName: String) {
        val fileManager = NSFileManager.defaultManager
        val path = "$modelsDir/$modelName"
        if (fileManager.fileExistsAtPath(path)) {
            fileManager.removeItemAtPath(path, null)
        }
    }

    actual override fun getModelSizeBytes(modelName: String): Long {
        val fileManager = NSFileManager.defaultManager
        val path = "$modelsDir/$modelName"
        if (!fileManager.fileExistsAtPath(path)) return 0L
        // For directories, walk files
        var totalSize = 0L
        val enumerator = fileManager.enumeratorAtPath(path) ?: return 0L
        while (true) {
            val file = enumerator.nextObject() as? String ?: break
            val filePath = "$path/$file"
            val fileAttrs = fileManager.attributesOfItemAtPath(filePath, null)
            totalSize += (fileAttrs?.get("NSFileSize") as? Long) ?: 0L
        }
        return totalSize
    }
}
