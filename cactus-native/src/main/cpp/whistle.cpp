#include "cactus.h"
#include <jni.h>
#include <vector>

// Access is serialized by Whistle.transcribe. Cactus owns process-wide model state
// and its tensors can reference the bytes supplied to cactus_load.
static std::vector<unsigned char> weights;

static void failure(JNIEnv *env, const char *message) {
    env->ThrowNew(env->FindClass("java/io/IOException"), message);
}

extern "C" JNIEXPORT void JNICALL
Java_coredevices_jotring_Whistle_load(JNIEnv *env, jobject, jbyteArray model) {
    if (!weights.empty()) return;
    weights.resize(env->GetArrayLength(model));
    env->GetByteArrayRegion(model, 0, weights.size(), reinterpret_cast<jbyte *>(weights.data()));
    if (env->ExceptionCheck()) { weights.clear(); return; }
    if (cactus_load(weights.data(), weights.size()) != 0 || !(cactus_models() & CACTUS_SPEECH)) {
        weights.clear();
        failure(env, "Could not load the bundled Whistle speech model");
    }
}

extern "C" JNIEXPORT jbyteArray JNICALL
Java_coredevices_jotring_Whistle_recognize(JNIEnv *env, jobject, jfloatArray audio, jbyteArray keywords) {
    const auto len = env->GetArrayLength(keywords);
    std::vector<char> hints(len + 1, 0);
    env->GetByteArrayRegion(keywords, 0, len, reinterpret_cast<jbyte *>(hints.data()));
    if (env->ExceptionCheck()) return nullptr;
    const auto samples = env->GetArrayLength(audio);
    auto *pcm = env->GetFloatArrayElements(audio, nullptr);
    if (!pcm) return nullptr;
    std::vector<char> out(65536);
    int result = cactus_transcribe(pcm, samples, "en", hints.data(), 0, out.data(), out.size());
    env->ReleaseFloatArrayElements(audio, pcm, JNI_ABORT);
    if (result < 0) { failure(env, "Whistle could not transcribe this recording"); return nullptr; }
    size_t length = 0;
    while (length < out.size() && out[length]) ++length;
    if (length == out.size()) { failure(env, "Whistle returned incomplete text"); return nullptr; }
    auto reply = env->NewByteArray(length);
    if (reply) env->SetByteArrayRegion(reply, 0, length, reinterpret_cast<const jbyte *>(out.data()));
    return reply;
}
