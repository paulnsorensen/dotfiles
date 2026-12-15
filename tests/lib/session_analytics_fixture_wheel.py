"""Write a tiny wheel and file-based index for the uv cache tests."""

import sys
from pathlib import Path
from zipfile import ZipFile

index = Path(sys.argv[1]) / "agent-session-analytics"
index.mkdir(parents=True, exist_ok=True)
version = sys.argv[2]
dist = f"agent_session_analytics-{version}"
info = f"{dist}.dist-info"

with ZipFile(index / f"{dist}-py3-none-any.whl", "w") as wheel:
    files = {
        "analytics_fixture.py": (
            "import os\n"
            "import sys\n"
            "from pathlib import Path\n"
            "def main():\n"
            "    if '--help' in sys.argv:\n"
            "        with (Path.home() / 'warmups').open('a') as log:\n"
            "            log.write('warm\\n')\n"
            "    else:\n"
            f"        print({version!r}, Path.home(), sys.prefix, os.environ['UV_OFFLINE'])\n"
        ),
        f"{info}/METADATA": (
            f"Metadata-Version: 2.1\nName: agent-session-analytics\nVersion: {version}\n"
        ),
        f"{info}/WHEEL": "Wheel-Version: 1.0\nRoot-Is-Purelib: true\nTag: py3-none-any\n",
        f"{info}/entry_points.txt": (
            "[console_scripts]\nagent-session-analytics = analytics_fixture:main\n"
        ),
    }
    for name, contents in files.items():
        wheel.writestr(name, contents)
    wheel.writestr(
        f"{info}/RECORD", "".join(f"{name},,\n" for name in (*files, f"{info}/RECORD"))
    )

(index / "index.html").write_text(
    f'<a href="{dist}-py3-none-any.whl">{dist}-py3-none-any.whl</a>',
    encoding="utf-8",
)
