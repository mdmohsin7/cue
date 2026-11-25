#include <aaudio/AAudio.h>
#include <jni.h>
#include <stdint.h>
#include <time.h>

// Probe the system's chosen output with silence. Speech uses a separate stream
// bound to that device. A disconnected stream is closed and never reopened.
static AAudioStream *open_output(int device, int rate, int channels) {
    AAudioStreamBuilder *builder = NULL;
    AAudioStream *stream = NULL;
    if (AAudio_createStreamBuilder(&builder) != AAUDIO_OK) return NULL;
    AAudioStreamBuilder_setDirection(builder, AAUDIO_DIRECTION_OUTPUT);
    AAudioStreamBuilder_setFormat(builder, AAUDIO_FORMAT_PCM_I16);
    AAudioStreamBuilder_setChannelCount(builder, channels);
    if (device > 0) AAudioStreamBuilder_setDeviceId(builder, device);
    if (rate > 0) AAudioStreamBuilder_setSampleRate(builder, rate);
    AAudioStreamBuilder_openStream(builder, &stream);
    AAudioStreamBuilder_delete(builder);
    if (stream && (AAudioStream_getChannelCount(stream) != channels || AAudioStream_requestStart(stream) != AAUDIO_OK)) {
        AAudioStream_close(stream);
        return NULL;
    }
    return stream;
}

static int silence_until_routed(AAudioStream *stream) {
    const int16_t silence[480 * 2] = {0};
    for (int i = 0; i < 24; ++i) {
        if (AAudioStream_write(stream, silence, 240, 30000000) < 0) return 0;
        int device = AAudioStream_getDeviceId(stream);
        if (device > 0) return device;
    }
    return 0;
}

JNIEXPORT jint JNICALL Java_coredevices_jotring_PrivateOutput_activeDevice(JNIEnv *env, jobject self) {
    AAudioStream *stream = open_output(0, 0, 1);
    if (!stream) return 0;
    int device = silence_until_routed(stream);
    AAudioStream_close(stream);
    return device;
}

JNIEXPORT void JNICALL Java_coredevices_jotring_PrivateOutput_play(JNIEnv *env, jobject self,
        jint device, jshortArray pcm, jint rate, jint channels, jobject gate) {
    if (device <= 0 || (channels != 1 && channels != 2) || rate < 8000 || rate > 96000) return;
    jclass flag_class = (*env)->GetObjectClass(env, gate);
    jmethodID allowed = (*env)->GetMethodID(env, flag_class, "get", "()Z");
    if (!allowed || !(*env)->CallBooleanMethod(env, gate, allowed)) return;
    AAudioStream *stream = open_output(device, rate, channels);
    if (!stream) return;
    if (silence_until_routed(stream) == device && AAudioStream_getChannelCount(stream) == channels &&
            AAudioStream_getSampleRate(stream) == rate && AAudioStream_getFormat(stream) == AAUDIO_FORMAT_PCM_I16) {
        const int total = (*env)->GetArrayLength(env, pcm) / channels;
        int offset = 0;
        int16_t block[480 * 2];
        for (int stalls = 0; offset < total && stalls < 12; ) {
            if (!(*env)->CallBooleanMethod(env, gate, allowed) || AAudioStream_getDeviceId(stream) != device) break;
            int count = total - offset < 480 ? total - offset : 480;
            (*env)->GetShortArrayRegion(env, pcm, offset * channels, count * channels, block);
            int written = AAudioStream_write(stream, block, count, 25000000);
            if (written < 0) break;
            offset += written;
            stalls = written == 0 ? stalls+1 : 0;
        }
        // Drain only while the very same route remains valid.
        for (int i = 0; offset == total && i < 120 && (*env)->CallBooleanMethod(env, gate, allowed) &&
                AAudioStream_getDeviceId(stream) == device &&
                AAudioStream_getFramesRead(stream) < AAudioStream_getFramesWritten(stream); ++i) {
            struct timespec pause = {0, 10000000};
            nanosleep(&pause, NULL);
        }
    }
    AAudioStream_requestStop(stream);
    AAudioStream_close(stream);
}
