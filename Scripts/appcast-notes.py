"""Convert the two GitHub Release sections into Sparkle's localized descriptions."""
import re
import sys
import xml.etree.ElementTree as ET


def descriptions(body):
    lines = body.strip().splitlines()
    headings = [i for i, line in enumerate(lines) if line.startswith("## ")]
    if len(headings) != 2 or headings[0] != 0:
        raise ValueError("Expected two ## headings, Chinese then English")
    result = {}
    for language, start in zip(("zh", "en"), headings):
        title = lines[start][3:].strip()
        if not title or bool(re.search(r"[\u3400-\u9fff]", title)) != (language == "zh"):
            raise ValueError("Expected a Chinese heading followed by an English heading")
        bullets = []
        for line in lines[start + 1:]:
            if not line.strip() and not bullets:
                continue
            if line.startswith("- ") and line[2:].strip():
                bullets.append(line)
            elif bullets and line.startswith(("  ", "\t")) and line.strip():
                bullets.append(line)
            else:
                break
        if not bullets:
            raise ValueError(f"Missing release highlights under {title}")
        result[language] = lines[start] + "\n\n" + "\n".join(bullets)
    # The first description is the fallback for other languages.
    for language in ("en", "zh"):
        element = ET.Element("description", {
            "xml:lang": language, "sparkle:format": "markdown"
        })
        element.text = result[language]
        yield ET.tostring(element, encoding="unicode")


if __name__ == "__main__":
    print("\n".join(descriptions(sys.stdin.read())))
