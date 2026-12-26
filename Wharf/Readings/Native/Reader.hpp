#pragma once
// Fixed didmar/ja-furigana small-6l layout. Generated from the pinned JR01 Q4
// files (03a0ef1d91ad5c24de3dc7895ae470d59b3fa0fd); no model data or graph.
#include <array>
#include <cstddef>
#include <cstdint>

namespace wharf::readings::layout {

struct File {
    std::size_t bytes;
    std::uint32_t manifestBytes;
    std::array<unsigned char, 32> sha256;
};

// Byte offsets are absolute. MatMul matrices are already output-major in JR01;
// other tensors keep their original order, flattening trailing dimensions.
struct Tensor {
    std::size_t offset;
    int rows, cols;
    bool quantized;
};
constexpr Tensor q4(std::size_t offset, int rows, int cols) { return {offset, rows, cols, true}; }
constexpr Tensor f32(std::size_t offset, int rows, int cols) { return {offset, rows, cols, false}; }

struct Linear { Tensor weight, bias; };
struct Norm { Tensor weight, bias; };
struct EncoderBlock {
    Linear query, key, value, attention;
    Norm afterAttention;
    Linear expand, reduce;
    Norm afterFF;
};
struct ScorerBlock {
    Linear qkv, attention;
    Norm afterAttention;
    Linear expand, reduce;
    Norm afterFF;
};
struct CrossBlock {
    Linear query, kv, attention;
    Norm afterAttention;
};

inline constexpr File encoder = {35106229, 8301, {
    0x81, 0xc0, 0xbc, 0xba, 0xf6, 0xe7, 0x9a, 0x80, 0x3d, 0x5d, 0xdd, 0xa0, 0x68, 0xcf, 0x21, 0x36,
    0x5e, 0x24, 0xeb, 0xac, 0xaf, 0xd6, 0x7d, 0x20, 0x3f, 0x3d, 0x77, 0x4a, 0x5f, 0x4a, 0xb1, 0x6c,
}};

inline constexpr Tensor words = q4(8309, 22012, 768); // encoder.embeddings.word_embeddings.weight_fp16
inline constexpr Norm wordNorm = {f32(9517493, 1, 768), f32(9520565, 1, 768)}; // encoder.embeddings.LayerNorm.weight + encoder.embeddings.LayerNorm.bias
inline constexpr Tensor relative = q4(9763253, 512, 768); // encoder.encoder.rel_embeddings.weight_fp16
inline constexpr Norm relativeNorm = {f32(9984437, 1, 768), f32(9987509, 1, 768)}; // encoder.encoder.LayerNorm.weight + encoder.encoder.LayerNorm.bias
inline constexpr Linear convolution = {q4(9990581, 768, 2304), f32(10985909, 1, 768)}; // encoder.encoder.conv.conv.weight_fp16 + encoder.encoder.conv.conv.bias
inline constexpr Norm convNorm = {f32(10988981, 1, 768), f32(10992053, 1, 768)}; // encoder.encoder.conv.LayerNorm.weight + encoder.encoder.conv.LayerNorm.bias
inline constexpr Linear projection = {q4(34885045, 512, 768), f32(10995125, 1, 512)}; // onnx::MatMul_3174_fp16 + enc_proj.bias

inline constexpr EncoderBlock encoderBlocks[] = {
    {
        {q4(10997173, 768, 768), f32(9523637, 1, 768)}, // onnx::MatMul_2848_fp16 + encoder.encoder.layer.0.attention.self.query_proj.bias
        {q4(11328949, 768, 768), f32(9526709, 1, 768)}, // onnx::MatMul_2852_fp16 + encoder.encoder.layer.0.attention.self.key_proj.bias
        {q4(11660725, 768, 768), f32(9529781, 1, 768)}, // onnx::MatMul_2856_fp16 + encoder.encoder.layer.0.attention.self.value_proj.bias
        {q4(11992501, 768, 768), f32(9532853, 1, 768)}, // onnx::MatMul_2902_fp16 + encoder.encoder.layer.0.attention.output.dense.bias
        {f32(9535925, 1, 768), f32(9538997, 1, 768)}, // encoder.encoder.layer.0.attention.output.LayerNorm.weight + encoder.encoder.layer.0.attention.output.LayerNorm.bias
        {q4(12324277, 3072, 768), f32(9542069, 1, 3072)}, // onnx::MatMul_2903_fp16 + encoder.encoder.layer.0.intermediate.dense.bias
        {q4(13651381, 768, 3072), f32(9554357, 1, 768)}, // onnx::MatMul_2904_fp16 + encoder.encoder.layer.0.output.dense.bias
        {f32(9557429, 1, 768), f32(9560501, 1, 768)}, // encoder.encoder.layer.0.output.LayerNorm.weight + encoder.encoder.layer.0.output.LayerNorm.bias
    },
    {
        {q4(14978485, 768, 768), f32(9563573, 1, 768)}, // onnx::MatMul_2905_fp16 + encoder.encoder.layer.1.attention.self.query_proj.bias
        {q4(15310261, 768, 768), f32(9566645, 1, 768)}, // onnx::MatMul_2909_fp16 + encoder.encoder.layer.1.attention.self.key_proj.bias
        {q4(15642037, 768, 768), f32(9569717, 1, 768)}, // onnx::MatMul_2913_fp16 + encoder.encoder.layer.1.attention.self.value_proj.bias
        {q4(15973813, 768, 768), f32(9572789, 1, 768)}, // onnx::MatMul_2955_fp16 + encoder.encoder.layer.1.attention.output.dense.bias
        {f32(9575861, 1, 768), f32(9578933, 1, 768)}, // encoder.encoder.layer.1.attention.output.LayerNorm.weight + encoder.encoder.layer.1.attention.output.LayerNorm.bias
        {q4(16305589, 3072, 768), f32(9582005, 1, 3072)}, // onnx::MatMul_2956_fp16 + encoder.encoder.layer.1.intermediate.dense.bias
        {q4(17632693, 768, 3072), f32(9594293, 1, 768)}, // onnx::MatMul_2957_fp16 + encoder.encoder.layer.1.output.dense.bias
        {f32(9597365, 1, 768), f32(9600437, 1, 768)}, // encoder.encoder.layer.1.output.LayerNorm.weight + encoder.encoder.layer.1.output.LayerNorm.bias
    },
    {
        {q4(18959797, 768, 768), f32(9603509, 1, 768)}, // onnx::MatMul_2958_fp16 + encoder.encoder.layer.2.attention.self.query_proj.bias
        {q4(19291573, 768, 768), f32(9606581, 1, 768)}, // onnx::MatMul_2962_fp16 + encoder.encoder.layer.2.attention.self.key_proj.bias
        {q4(19623349, 768, 768), f32(9609653, 1, 768)}, // onnx::MatMul_2966_fp16 + encoder.encoder.layer.2.attention.self.value_proj.bias
        {q4(19955125, 768, 768), f32(9612725, 1, 768)}, // onnx::MatMul_3008_fp16 + encoder.encoder.layer.2.attention.output.dense.bias
        {f32(9615797, 1, 768), f32(9618869, 1, 768)}, // encoder.encoder.layer.2.attention.output.LayerNorm.weight + encoder.encoder.layer.2.attention.output.LayerNorm.bias
        {q4(20286901, 3072, 768), f32(9621941, 1, 3072)}, // onnx::MatMul_3009_fp16 + encoder.encoder.layer.2.intermediate.dense.bias
        {q4(21614005, 768, 3072), f32(9634229, 1, 768)}, // onnx::MatMul_3010_fp16 + encoder.encoder.layer.2.output.dense.bias
        {f32(9637301, 1, 768), f32(9640373, 1, 768)}, // encoder.encoder.layer.2.output.LayerNorm.weight + encoder.encoder.layer.2.output.LayerNorm.bias
    },
    {
        {q4(22941109, 768, 768), f32(9643445, 1, 768)}, // onnx::MatMul_3011_fp16 + encoder.encoder.layer.3.attention.self.query_proj.bias
        {q4(23272885, 768, 768), f32(9646517, 1, 768)}, // onnx::MatMul_3015_fp16 + encoder.encoder.layer.3.attention.self.key_proj.bias
        {q4(23604661, 768, 768), f32(9649589, 1, 768)}, // onnx::MatMul_3019_fp16 + encoder.encoder.layer.3.attention.self.value_proj.bias
        {q4(23936437, 768, 768), f32(9652661, 1, 768)}, // onnx::MatMul_3061_fp16 + encoder.encoder.layer.3.attention.output.dense.bias
        {f32(9655733, 1, 768), f32(9658805, 1, 768)}, // encoder.encoder.layer.3.attention.output.LayerNorm.weight + encoder.encoder.layer.3.attention.output.LayerNorm.bias
        {q4(24268213, 3072, 768), f32(9661877, 1, 3072)}, // onnx::MatMul_3062_fp16 + encoder.encoder.layer.3.intermediate.dense.bias
        {q4(25595317, 768, 3072), f32(9674165, 1, 768)}, // onnx::MatMul_3063_fp16 + encoder.encoder.layer.3.output.dense.bias
        {f32(9677237, 1, 768), f32(9680309, 1, 768)}, // encoder.encoder.layer.3.output.LayerNorm.weight + encoder.encoder.layer.3.output.LayerNorm.bias
    },
    {
        {q4(26922421, 768, 768), f32(9683381, 1, 768)}, // onnx::MatMul_3064_fp16 + encoder.encoder.layer.4.attention.self.query_proj.bias
        {q4(27254197, 768, 768), f32(9686453, 1, 768)}, // onnx::MatMul_3068_fp16 + encoder.encoder.layer.4.attention.self.key_proj.bias
        {q4(27585973, 768, 768), f32(9689525, 1, 768)}, // onnx::MatMul_3072_fp16 + encoder.encoder.layer.4.attention.self.value_proj.bias
        {q4(27917749, 768, 768), f32(9692597, 1, 768)}, // onnx::MatMul_3114_fp16 + encoder.encoder.layer.4.attention.output.dense.bias
        {f32(9695669, 1, 768), f32(9698741, 1, 768)}, // encoder.encoder.layer.4.attention.output.LayerNorm.weight + encoder.encoder.layer.4.attention.output.LayerNorm.bias
        {q4(28249525, 3072, 768), f32(9701813, 1, 3072)}, // onnx::MatMul_3115_fp16 + encoder.encoder.layer.4.intermediate.dense.bias
        {q4(29576629, 768, 3072), f32(9714101, 1, 768)}, // onnx::MatMul_3116_fp16 + encoder.encoder.layer.4.output.dense.bias
        {f32(9717173, 1, 768), f32(9720245, 1, 768)}, // encoder.encoder.layer.4.output.LayerNorm.weight + encoder.encoder.layer.4.output.LayerNorm.bias
    },
    {
        {q4(30903733, 768, 768), f32(9723317, 1, 768)}, // onnx::MatMul_3117_fp16 + encoder.encoder.layer.5.attention.self.query_proj.bias
        {q4(31235509, 768, 768), f32(9726389, 1, 768)}, // onnx::MatMul_3121_fp16 + encoder.encoder.layer.5.attention.self.key_proj.bias
        {q4(31567285, 768, 768), f32(9729461, 1, 768)}, // onnx::MatMul_3125_fp16 + encoder.encoder.layer.5.attention.self.value_proj.bias
        {q4(31899061, 768, 768), f32(9732533, 1, 768)}, // onnx::MatMul_3167_fp16 + encoder.encoder.layer.5.attention.output.dense.bias
        {f32(9735605, 1, 768), f32(9738677, 1, 768)}, // encoder.encoder.layer.5.attention.output.LayerNorm.weight + encoder.encoder.layer.5.attention.output.LayerNorm.bias
        {q4(32230837, 3072, 768), f32(9741749, 1, 3072)}, // onnx::MatMul_3168_fp16 + encoder.encoder.layer.5.intermediate.dense.bias
        {q4(33557941, 768, 3072), f32(9754037, 1, 768)}, // onnx::MatMul_3169_fp16 + encoder.encoder.layer.5.output.dense.bias
        {f32(9757109, 1, 768), f32(9760181, 1, 768)}, // encoder.encoder.layer.5.output.LayerNorm.weight + encoder.encoder.layer.5.output.LayerNorm.bias
    },
};

inline constexpr File scorer = {8552797, 4817, {
    0x6a, 0xf7, 0x3b, 0x19, 0x4a, 0x73, 0x89, 0xdd, 0xe8, 0xf0, 0x99, 0x3d, 0xb7, 0x00, 0x4d, 0xf1,
    0x58, 0x8e, 0xd1, 0xfb, 0xf0, 0xc9, 0x30, 0x70, 0x48, 0x9e, 0xb9, 0x64, 0x55, 0x79, 0xfb, 0x45,
}};

inline constexpr Tensor readings = q4(4825, 152, 256); // reading_emb.weight_fp16
inline constexpr Linear readingProjection = {q4(221533, 512, 256), f32(26713, 1, 512)}; // onnx::MatMul_705_fp16 + reading_proj.bias
inline constexpr Tensor surfacePosition = q4(28761, 64, 512); // surf_pos_emb.weight_fp16
inline constexpr Tensor readingPosition = q4(47193, 64, 512); // read_pos_emb.weight_fp16
inline constexpr Linear lexicalHidden = {f32(196697, 64, 8), f32(198745, 1, 64)}; // lexical_proj.0.weight + lexical_proj.0.bias
inline constexpr Linear lexicalOutput = {q4(199001, 512, 64), f32(217433, 1, 512)}; // lexical_proj.2.weight_fp16 + lexical_proj.2.bias
inline constexpr Linear scoreHead = {f32(219481, 1, 512), f32(221529, 1, 1)}; // score_head.weight + score_head.bias

inline constexpr ScorerBlock scorerBlocks[] = {
    {
        {q4(295261, 1536, 512), f32(65625, 1, 1536)}, // onnx::MatMul_706_fp16 + enc_layers.0.layer.self_attn.in_proj_bias
        {q4(737629, 512, 512), f32(71769, 1, 512)}, // onnx::MatMul_713_fp16 + enc_layers.0.layer.self_attn.out_proj.bias
        {f32(84057, 1, 512), f32(86105, 1, 512)}, // enc_layers.0.layer.norm1.weight + enc_layers.0.layer.norm1.bias
        {q4(885085, 2048, 512), f32(73817, 1, 2048)}, // onnx::MatMul_714_fp16 + enc_layers.0.layer.linear1.bias
        {q4(1474909, 512, 2048), f32(82009, 1, 512)}, // onnx::MatMul_715_fp16 + enc_layers.0.layer.linear2.bias
        {f32(88153, 1, 512), f32(90201, 1, 512)}, // enc_layers.0.layer.norm2.weight + enc_layers.0.layer.norm2.bias
    },
    {
        {q4(2064733, 1536, 512), f32(92249, 1, 1536)}, // onnx::MatMul_716_fp16 + enc_layers.1.layer.self_attn.in_proj_bias
        {q4(2507101, 512, 512), f32(98393, 1, 512)}, // onnx::MatMul_723_fp16 + enc_layers.1.layer.self_attn.out_proj.bias
        {f32(110681, 1, 512), f32(112729, 1, 512)}, // enc_layers.1.layer.norm1.weight + enc_layers.1.layer.norm1.bias
        {q4(2654557, 2048, 512), f32(100441, 1, 2048)}, // onnx::MatMul_724_fp16 + enc_layers.1.layer.linear1.bias
        {q4(3244381, 512, 2048), f32(108633, 1, 512)}, // onnx::MatMul_725_fp16 + enc_layers.1.layer.linear2.bias
        {f32(114777, 1, 512), f32(116825, 1, 512)}, // enc_layers.1.layer.norm2.weight + enc_layers.1.layer.norm2.bias
    },
    {
        {q4(3834205, 1536, 512), f32(118873, 1, 1536)}, // onnx::MatMul_726_fp16 + dec_layers.0.layer.self_qkv.bias
        {q4(4276573, 512, 512), f32(125017, 1, 512)}, // onnx::MatMul_733_fp16 + dec_layers.0.layer.self_out.bias
        {f32(127065, 1, 512), f32(129113, 1, 512)}, // dec_layers.0.layer.norm1.weight + dec_layers.0.layer.norm1.bias
        {q4(5013853, 2048, 512), f32(143449, 1, 2048)}, // onnx::MatMul_752_fp16 + dec_layers.0.layer.ff1.bias
        {q4(5603677, 512, 2048), f32(151641, 1, 512)}, // onnx::MatMul_753_fp16 + dec_layers.0.layer.ff2.bias
        {f32(153689, 1, 512), f32(155737, 1, 512)}, // dec_layers.0.layer.norm3.weight + dec_layers.0.layer.norm3.bias
    },
    {
        {q4(6193501, 1536, 512), f32(157785, 1, 1536)}, // onnx::MatMul_754_fp16 + dec_layers.1.layer.self_qkv.bias
        {q4(6635869, 512, 512), f32(163929, 1, 512)}, // onnx::MatMul_761_fp16 + dec_layers.1.layer.self_out.bias
        {f32(165977, 1, 512), f32(168025, 1, 512)}, // dec_layers.1.layer.norm1.weight + dec_layers.1.layer.norm1.bias
        {q4(7373149, 2048, 512), f32(182361, 1, 2048)}, // onnx::MatMul_768_fp16 + dec_layers.1.layer.ff1.bias
        {q4(7962973, 512, 2048), f32(190553, 1, 512)}, // onnx::MatMul_769_fp16 + dec_layers.1.layer.ff2.bias
        {f32(192601, 1, 512), f32(194649, 1, 512)}, // dec_layers.1.layer.norm3.weight + dec_layers.1.layer.norm3.bias
    },
};

inline constexpr CrossBlock crossBlocks[] = {
    {
        {q4(4424029, 512, 512), f32(131161, 1, 512)}, // onnx::MatMul_734_fp16 + dec_layers.0.layer.cross_q.bias
        {q4(4571485, 1024, 512), f32(133209, 1, 1024)}, // onnx::MatMul_738_fp16 + dec_layers.0.layer.cross_kv.bias
        {q4(4866397, 512, 512), f32(137305, 1, 512)}, // onnx::MatMul_751_fp16 + dec_layers.0.layer.cross_out.bias
        {f32(139353, 1, 512), f32(141401, 1, 512)}, // dec_layers.0.layer.norm2.weight + dec_layers.0.layer.norm2.bias
    },
    {
        {q4(6783325, 512, 512), f32(170073, 1, 512)}, // onnx::MatMul_762_fp16 + dec_layers.1.layer.cross_q.bias
        {q4(6930781, 1024, 512), f32(172121, 1, 1024)}, // onnx::MatMul_766_fp16 + dec_layers.1.layer.cross_kv.bias
        {q4(7225693, 512, 512), f32(176217, 1, 512)}, // onnx::MatMul_767_fp16 + dec_layers.1.layer.cross_out.bias
        {f32(178265, 1, 512), f32(180313, 1, 512)}, // dec_layers.1.layer.norm2.weight + dec_layers.1.layer.norm2.bias
    },
};

} // namespace wharf::readings::layout
