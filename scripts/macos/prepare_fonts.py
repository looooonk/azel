"""Fetch Azel's desktop typeface from Fontshare before building the Swift package."""

import io
from pathlib import Path
import subprocess
import tempfile
import zipfile

MAC = Path(__file__).resolve().parents[2] / "apps/macos"
DESTINATION = MAC / "Sources/AzelMac/Resources/Satoshi"
ARCHIVE_URL = "https://api.fontshare.com/v2/fonts/download/satoshi"
MEMBERS = (
    "Fonts/TTF/Satoshi-Variable.ttf",
    "Fonts/TTF/Satoshi-VariableItalic.ttf",
    "License/FFL.txt",
)


def prepare_fonts():
    if all((DESTINATION / Path(name).name).is_file() for name in MEMBERS):
        return

    archive = subprocess.check_output(
        [
            "curl",
            "--fail",
            "--silent",
            "--show-error",
            "--location",
            "--retry",
            "3",
            ARCHIVE_URL,
        ]
    )
    with zipfile.ZipFile(io.BytesIO(archive)) as fonts:
        # Publish only complete files, including when two builds start together.
        with tempfile.TemporaryDirectory(dir=DESTINATION.parent) as temp:
            staging = Path(temp)
            for name in MEMBERS:
                (staging / Path(name).name).write_bytes(
                    fonts.read("Satoshi_Complete/" + name)
                )
            DESTINATION.mkdir(exist_ok=True)
            for file in staging.iterdir():
                file.replace(DESTINATION / file.name)


if __name__ == "__main__":
    prepare_fonts()
