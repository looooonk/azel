"""Write a synthetic thread/read result for the desktop history benchmarks."""

import argparse
import json
import sys


def turn(index, overlap, file_reads=False):
    request_id = f"u{index}" if overlap or index != 0 else "other-u0"
    request = {
        "type": "userMessage",
        "id": request_id,
        "content": [{"type": "text", "text": f"Please check module {index} for errors."}],
    }
    commands = [
        {
            "type": "commandExecution",
            "id": f"c{index}.{call}",
            "command": f"rg pattern{call} Sources/Module{index}",
            "aggregatedOutput": "line from a module\n" * 64,
            "status": "completed",
        }
        for call in range(6)
    ]
    if file_reads:
        for call, command in enumerate(commands):
            name = f"Part{call}.swift"
            path = f"Sources/Module{index}/{name}"
            command.update(
                cwd="/tmp",
                command=f"cat {path}",
                commandActions=[{"type": "read", "name": name, "path": path}],
            )
    reply = {
        "id": f"a{index}",
        "type": "agentMessage",
        "text": (
            f"## Results for module {index}\n\n"
            "I checked **three** files and fixed the error in `module.swift`.\n\n"
            "- Removed the unused variable.\n- Verified the code builds.\n\n"
            "Everything is passing."
        ),
    }
    return {
        "id": f"t{index}",
        "status": "completed",
        "durationMs": 42000,
        "items": [request, *commands, reply],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--turns", type=int, default=600)
    parser.add_argument(
        "--overlap", action="store_true", help="Reuse the initial test chat's first request ID"
    )
    parser.add_argument(
        "--file-reads", action="store_true", help="Include a structured file read and source link for every command"
    )
    parser.add_argument(
        "--code-lines", type=int, default=0, help="Include a large fenced code block in the last reply"
    )
    args = parser.parse_args()
    if args.turns < 1:
        parser.error("A history must contain at least one turn.")
    if args.code_lines < 0:
        parser.error("The number of code lines cannot be negative.")
    turns = [turn(index, args.overlap, args.file_reads) for index in range(args.turns)]
    if args.code_lines:
        code = "\n".join(
            f"    let item_{i} = await lookup(tools: tools, key: {i})" if i % 17 else ""
            for i in range(args.code_lines)
        )
        turns[-1]["items"][-1]["text"] = (
            "Try this implementation.\n\n```swift\n" + code + "\n```\n\nThis completes the lookup."
        )
    json.dump({"thread": {"id": "long", "cwd": "/tmp", "turns": turns}}, sys.stdout)


if __name__ == "__main__":
    main()
