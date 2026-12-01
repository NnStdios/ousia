// C entry points into Basis Universal's transcoder, whose API is C++, for
// src/renderer/ktx2.zig. Safe from any thread; each call owns its state.

#include <mutex>
#include "transcoder/basisu_transcoder.h"

struct OusiaKtx2Info {
    uint32_t width;
    uint32_t height;
    uint32_t level_count;
    bool srgb;
    bool hdr;
};

// Opens `bytes` (which must outlive the handle) and fills `info`; null when
// it is not a 2D Basis KTX2 file.
extern "C" void *ousia_ktx2_open(const uint8_t *bytes, uint32_t len, OusiaKtx2Info *info)
{
    static std::once_flag initialized;
    std::call_once(initialized, [] { basist::basisu_transcoder_init(); });

    basist::ktx2_transcoder *transcoder = new basist::ktx2_transcoder();
    if (!transcoder->init(bytes, len) || transcoder->get_layers() > 1 ||
        transcoder->get_faces() != 1 || !transcoder->start_transcoding()) {
        delete transcoder;
        return nullptr;
    }
    info->width = transcoder->get_width();
    info->height = transcoder->get_height();
    info->level_count = transcoder->get_levels() ? transcoder->get_levels() : 1;
    info->srgb = transcoder->is_srgb();
    info->hdr = transcoder->is_hdr();
    return transcoder;
}

// Transcodes mip `level` into `blocks`, room for `block_count` blocks: to
// BC6H for an HDR file, else to BC7.
extern "C" bool ousia_ktx2_transcode(void *handle, uint32_t level, uint8_t *blocks, uint32_t block_count)
{
    basist::ktx2_transcoder *transcoder = static_cast<basist::ktx2_transcoder *>(handle);
    const basist::transcoder_texture_format target =
        transcoder->is_hdr() ? basist::transcoder_texture_format::cTFBC6H : basist::transcoder_texture_format::cTFBC7_RGBA;
    return transcoder->transcode_image_level(level, 0, 0, blocks, block_count, target);
}

extern "C" void ousia_ktx2_close(void *handle)
{
    delete static_cast<basist::ktx2_transcoder *>(handle);
}
