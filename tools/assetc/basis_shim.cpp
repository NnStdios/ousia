// C entry points into Basis Universal's encoder, whose API is C++, for
// tools/assetc/basis.zig.

#include <stdlib.h>
#include <string.h>
#include <mutex>
#include <thread>
#include "encoder/basisu_comp.h"

static basisu::image toImage(const uint8_t *rgba, uint32_t width, uint32_t height)
{
    basisu::image image(width, height);
    memcpy(image.get_ptr(), rgba, size_t(width) * height * 4);
    return image;
}

extern "C" bool ousia_basis_encode_xubc7(
    const uint8_t *const *levels, uint32_t level_count, uint32_t width, uint32_t height,
    bool srgb, int quality, int bc7_level, uint8_t **out, size_t *out_len)
{
    static std::once_flag initialized;
    std::call_once(initialized, [] { basisu::basisu_encoder_init(); });

    basisu::basis_compressor_params params;
    if (!params.set_format_mode_and_quality_effort(basist::basis_tex_format::cXUBC7, quality))
        return false;
    params.set_srgb_options(srgb);
    params.set_ldr_srgb_channel_weights(srgb);
    params.m_xubc7_encoder = (int)basisu::xbc7::bc7_encoder_type::cBC7E_Scalar;
    params.m_xubc7_bc7e_scalar_level = bc7_level;
    params.m_create_ktx2_file = true;
    params.m_status_output = false;

    params.m_source_images.push_back(toImage(levels[0], width, height));
    if (level_count > 1) {
        basisu::vector<basisu::image> mipmaps;
        for (uint32_t level = 1; level < level_count; level++) {
            const uint32_t level_width = width >> level ? width >> level : 1;
            const uint32_t level_height = height >> level ? height >> level : 1;
            mipmaps.push_back(toImage(levels[level], level_width, level_height));
        }
        params.m_source_mipmap_images.push_back(mipmaps);
    }

    // The pool counts the calling thread, so this uses every core.
    basisu::job_pool pool(std::max(1u, std::thread::hardware_concurrency()));
    params.m_pJob_pool = &pool;
    params.m_multithreading = true;

    basisu::basis_compressor compressor;
    if (!compressor.init(params) || compressor.process() != basisu::basis_compressor::cECSuccess)
        return false;
    const basisu::uint8_vec &file = compressor.get_output_ktx2_file();
    *out = static_cast<uint8_t *>(malloc(file.size()));
    if (!*out)
        return false;
    memcpy(*out, file.data(), file.size());
    *out_len = file.size();
    return true;
}

extern "C" void ousia_basis_free(uint8_t *bytes)
{
    free(bytes);
}

// For assetc's tests: unpacks one level of a KTX2 file to RGBA8 pixels.
extern "C" bool ousia_basis_unpack_rgba(const uint8_t *ktx2, uint32_t len, uint32_t level, uint8_t *rgba, uint32_t pixel_count)
{
    basist::ktx2_transcoder transcoder;
    if (!transcoder.init(ktx2, len) || !transcoder.start_transcoding())
        return false;
    return transcoder.transcode_image_level(level, 0, 0, rgba, pixel_count, basist::transcoder_texture_format::cTFRGBA32);
}

// Encodes one linear RGB float image (four floats per pixel, alpha ignored)
// as UASTC HDR 4x4 in a KTX2 file, which transcodes to BC6H.
extern "C" bool ousia_basis_encode_uastc_hdr(const float *rgba, uint32_t width, uint32_t height, uint8_t **out, size_t *out_len)
{
    static std::once_flag initialized;
    std::call_once(initialized, [] { basisu::basisu_encoder_init(); });

    basisu::basis_compressor_params params;
    if (!params.set_format_mode_and_quality_effort(basist::basis_tex_format::cUASTC_HDR_4x4))
        return false;
    params.m_create_ktx2_file = true;
    params.m_status_output = false;

    basisu::imagef image(width, height);
    memcpy(image.get_ptr(), rgba, size_t(width) * height * 4 * sizeof(float));
    params.m_source_images_hdr.push_back(image);

    basisu::job_pool pool(std::max(1u, std::thread::hardware_concurrency()));
    params.m_pJob_pool = &pool;
    params.m_multithreading = true;

    basisu::basis_compressor compressor;
    if (!compressor.init(params) || compressor.process() != basisu::basis_compressor::cECSuccess)
        return false;
    const basisu::uint8_vec &file = compressor.get_output_ktx2_file();
    *out = static_cast<uint8_t *>(malloc(file.size()));
    if (!*out)
        return false;
    memcpy(*out, file.data(), file.size());
    *out_len = file.size();
    return true;
}

// For assetc's tests: unpacks a HDR KTX2 file's first level to RGBA half floats.
extern "C" bool ousia_basis_unpack_rgba_half(const uint8_t *ktx2, uint32_t len, uint16_t *rgba, uint32_t pixel_count)
{
    basist::ktx2_transcoder transcoder;
    if (!transcoder.init(ktx2, len) || !transcoder.is_hdr() || !transcoder.start_transcoding())
        return false;
    return transcoder.transcode_image_level(0, 0, 0, rgba, pixel_count, basist::transcoder_texture_format::cTFRGBA_HALF);
}
