#!/usr/bin/env python3
"""Writes OmniVideo/Local/ModelFiles.swift: every file of the models the app downloads, at a fixed
version and with its checksum, so that a download is either exactly this file or refused.
Only needed to change models. Usage: Scripts/list-models.py"""
import hashlib, json, pathlib, urllib.request

HUB = "https://huggingface.co"
WHISPER = "openai_whisper-large-v3-v20240930_626MB/"
SPEAKERS = ("speaker_segmenter/pyannote-v3/W8A16/", "speaker_embedder/pyannote-v3/W8A16/", "speaker_clusterer/pyannote-v4/W32A32/")
# name: [(repository, which files, what to cut off the start of their path)]
MODELS = {
    "speech": [("argmaxinc/whisperkit-coreml", lambda p: p.startswith(WHISPER), WHISPER),
               ("openai/whisper-large-v3", lambda p: p in ("tokenizer.json", "tokenizer_config.json"), "")],
    "speakers": [("argmaxinc/speakerkit-coreml", lambda p: p.startswith(SPEAKERS) and not p.endswith("README.txt"), "")],
    "gemmaE4B": [("google/gemma-4-E4B-it-qat-q4_0-gguf", lambda p: p.endswith(".gguf"), "")],
    "gemma12B": [("google/gemma-4-12B-it-qat-q4_0-gguf", lambda p: p.endswith(".gguf"), "")],
    "gemma26B": [("google/gemma-4-26B-A4B-it-qat-q4_0-gguf", lambda p: p.endswith(".gguf"), "")],
}

def get(url):
    with urllib.request.urlopen(url, timeout=60) as answer: return answer.read()

out = ["// Written by Scripts/list-models.py. Do not edit.", "", "extension LocalModel {", "    static let files: [LocalModel: [File]] = ["]
for name, sources in MODELS.items():
    out.append(f"        .{name}: [")
    for repo, wanted, cut in sources:
        info = json.loads(get(f"{HUB}/api/models/{repo}?blobs=true"))
        for file in info["siblings"]:
            path = file["rfilename"]
            if not wanted(path): continue
            sha = (file.get("lfs") or {}).get("sha256") or hashlib.sha256(get(f"{HUB}/{repo}/resolve/{info['sha']}/{path}")).hexdigest()
            out.append(f'            File("{repo}", "{info["sha"]}", "{path}", as: "{path.removeprefix(cut)}", {file["size"]}, "{sha}"),')
    out.append("        ],")
out += ["    ]", "}", ""]
target = pathlib.Path(__file__).parent.parent / "OmniVideo/Local/ModelFiles.swift"
target.parent.mkdir(exist_ok=True)
target.write_text("\n".join(out))
