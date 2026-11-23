package coredevices.ring.model

import android.content.Context
import org.koin.mp.KoinPlatform
import java.io.File

actual class CactusModelProvider actual constructor() : coredevices.util.transcription.CactusModelPathProvider {
    private val context: Context get() = KoinPlatform.getKoin().get()
    private val modelsDir: File get() = context.filesDir.resolve("models").also { it.mkdirs() }

    actual override suspend fun getSTTModelPath(modelName: String, version: String): String =
        throw UnsupportedOperationException("Legacy model downloads are unavailable")

    actual override suspend fun getLMModelPath(): String =
        throw UnsupportedOperationException("Legacy model downloads are unavailable")

    actual override fun isModelDownloaded(modelName: String): Boolean {
        val modelDir = modelsDir.resolve(modelName)
        return modelDir.exists() && modelDir.resolve("config.txt").exists()
    }

    actual override fun getDownloadedModels(): List<String> {
        return modelsDir.listFiles()
            ?.filter { it.isDirectory && it.resolve("config.txt").exists() }
            ?.map { it.name }
            ?: emptyList()
    }

    actual override fun getIncompatibleModels(): List<String> = getDownloadedModels()

    actual override fun deleteModel(modelName: String) {
        modelsDir.resolve(modelName).deleteRecursively()
    }

    actual override fun getModelSizeBytes(modelName: String): Long {
        val dir = modelsDir.resolve(modelName)
        return if (dir.exists()) dir.walkTopDown().sumOf { it.length() } else 0L
    }
}
