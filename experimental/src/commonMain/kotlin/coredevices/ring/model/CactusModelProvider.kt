package coredevices.ring.model

import coredevices.util.transcription.CactusModelPathProvider

/** Inventory of model files left by older installations, for storage management. */
expect class CactusModelProvider() : CactusModelPathProvider {
    override suspend fun getSTTModelPath(modelName: String, version: String): String
    override suspend fun getLMModelPath(): String
    override fun isModelDownloaded(modelName: String): Boolean
    override fun getDownloadedModels(): List<String>
    override fun getIncompatibleModels(): List<String>
    override fun deleteModel(modelName: String)
    override fun getModelSizeBytes(modelName: String): Long
}

internal fun modelNeedsReplacement(
    name: String,
    compatibleNames: Set<String>,
    versionMatches: Boolean,
    bundledInApp: Boolean,
): Boolean = name !in compatibleNames || (!versionMatches && !bundledInApp)
