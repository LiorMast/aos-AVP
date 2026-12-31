#!/usr/bin/env python3
"""
Makes Video/assets/picture_model.tflite, which tells what a picture shows (PictureModel.java, and
"Image recognition" in Video/doc/CATEGORY_SUGGESTIONS.md): the image half of TinyCLIP ViT-8M/16, whose
licence is MIT, for LiteRT, its weights in 8 bits.

    python3 -m venv env
    env/bin/pip install --extra-index-url https://download.pytorch.org/whl/cpu torch==2.16.0 litert-torch==0.12.0 safetensors
    env/bin/python script/convert_picture_model.py model.safetensors Video/assets/picture_model.tflite

model.safetensors is the one of
https://huggingface.co/wkcn/TinyCLIP-ViT-8M-16-Text-3M-YFCC15M/tree/a2a8c6eaa2549ad66eb7c31b85022bf58273a26c

Input: 1 x 224 x 224 x 3 floats, the red, green and blue of each pixel from 0 to 255.
Output: 256 floats, a vector of length 1; the cosine of two of them tells how alike two pictures are. The
original gives 512, but the model is only 256 wide before that: turned the right way, half of them are 0.
"""
import os
import sys
import tempfile

import litert_torch
import torch
from litert_quantizer import quantizer, recipe
from safetensors.torch import load_file
from torch import nn

WIDTH, HEADS, LAYERS, PATCH, SIZE = 256, 4, 10, 16, 224
MEAN = (0.48145466, 0.4578275, 0.40821073)
DEVIATION = (0.26862954, 0.26130258, 0.27577711)


class Layer(nn.Module):
    def __init__(self):
        super().__init__()
        self.layer_norm1, self.layer_norm2 = nn.LayerNorm(WIDTH), nn.LayerNorm(WIDTH)
        self.self_attn = nn.ModuleDict({name: nn.Linear(WIDTH, WIDTH) for name in ("q_proj", "k_proj", "v_proj", "out_proj")})
        self.mlp = nn.ModuleDict({"fc1": nn.Linear(WIDTH, 4 * WIDTH), "fc2": nn.Linear(4 * WIDTH, WIDTH)})

    def forward(self, x):
        y = self.layer_norm1(x)
        q, k, v = (self.self_attn[name](y).reshape(1, -1, HEADS, WIDTH // HEADS).transpose(1, 2)
                   for name in ("q_proj", "k_proj", "v_proj"))
        shares = torch.softmax(q @ k.transpose(2, 3) * (WIDTH // HEADS) ** -0.5, dim=-1)
        x = x + self.self_attn["out_proj"]((shares @ v).transpose(1, 2).reshape(1, -1, WIDTH))
        return x + self.mlp["fc2"](nn.functional.gelu(self.mlp["fc1"](self.layer_norm2(x))))


class PictureModel(nn.Module):
    def __init__(self, weights):
        super().__init__()
        self.patches = nn.Conv2d(3, WIDTH, PATCH, PATCH, bias=False)
        self.pre_layrnorm, self.post_layernorm = nn.LayerNorm(WIDTH), nn.LayerNorm(WIDTH)
        self.layers = nn.ModuleList(Layer() for _ in range(LAYERS))
        self.first = nn.Parameter(torch.empty(1, 1, WIDTH))
        self.places = nn.Parameter(torch.empty(1, (SIZE // PATCH) ** 2 + 1, WIDTH))
        self.projection = nn.Linear(WIDTH, WIDTH, bias=False)
        self.register_buffer("mean", 255 * torch.tensor(MEAN))
        self.register_buffer("deviation", 255 * torch.tensor(DEVIATION))
        own = self.state_dict()
        # a rotation x a square one: the rotation changes no angle, so it is left out
        own["projection.weight"] = torch.linalg.qr(weights["visual_projection.weight"])[1]
        renamed = {"embeddings.patch_embedding.weight": "patches.weight", "embeddings.class_embedding": "first",
                   "embeddings.position_embedding.weight": "places"}
        for name, value in weights.items():
            if not name.startswith("vision_model.") or name.endswith("position_ids"):
                continue
            name = name.removeprefix("vision_model.")
            name = renamed.get(name, name.removeprefix("encoder."))
            own[name] = value.reshape(own[name].shape)
        self.load_state_dict(own)

    def forward(self, pixels):
        x = self.patches(((pixels - self.mean) / self.deviation).permute(0, 3, 1, 2))
        x = torch.cat([self.first, x.flatten(2).transpose(1, 2)], dim=1) + self.places
        x = self.pre_layrnorm(x)
        for layer in self.layers:
            x = layer(x)
        x = self.projection(self.post_layernorm(x[:, 0]))
        return x / torch.sqrt((x * x).sum(dim=-1, keepdim=True))


def main(source, target):
    model = PictureModel(load_file(source)).eval()
    with tempfile.TemporaryDirectory() as folder:
        exact = os.path.join(folder, "exact.tflite")
        litert_torch.convert(model, (torch.zeros(1, SIZE, SIZE, 3),)).export(exact)
        quantizer.Quantizer(exact, recipe.dynamic_wi8_afp32()).quantize().export_model(target, overwrite=True)


if __name__ == "__main__":
    main(*sys.argv[1:])
