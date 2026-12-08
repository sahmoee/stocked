"""Exercise the exact Swift cache SQL against isolated synthetic SQLite rows."""
import json
from pathlib import Path
import re
import sqlite3

base = Path(__file__).resolve().parents[1]
source = (base / "Stocked/GrowthDatabase.swift").read_text()
sync = (base / "Stocked/HarvestRecipeSync.swift").read_text()
sql = re.search(r'let removalSQL = """(.*?)"""', source, re.S)[1]
prefix = re.search(r'let photoPrefix = "(.*?)"', sync)[1]
db = sqlite3.connect(":memory:")
db.execute("CREATE TABLE public_recipe_catalogue (source TEXT UNIQUE, payload BLOB)")
db.execute("CREATE TABLE private_recipes (id TEXT, payload BLOB)")
key, other = "a" * 64, "b" * 64
image = lambda k: prefix + k + "/" + "c" * 64 + ".jpg"
def store(source, url):
    db.execute("INSERT INTO public_recipe_catalogue VALUES (?, ?)", (source, json.dumps({"imageURL": url}).encode()))
def names():
    return {r[0] for r in db.execute("SELECT source FROM public_recipe_catalogue")}

store("withdrawn-target", image(key))
store("other-managed", image(other))
store("legacy-same-id", image(key).replace("api.sowensstudios.com", "legacy.example.test"))
store("spoof-url", "https://third-party.example.test/" + image(key))
db.execute("INSERT INTO private_recipes VALUES (?, ?)", (key, json.dumps({"imageURL": image(key)}).encode()))
before = names()
db.execute(sql, ("[]", prefix))
assert names() == before, "Missing rows are not inferred to be withdrawn"
db.execute(sql, (json.dumps([key]), prefix))
assert names() == before - {"withdrawn-target"}
db.execute(sql, (json.dumps([key]), prefix))
assert names() == before - {"withdrawn-target"}, "Replay must be harmless"
assert db.execute("SELECT id FROM private_recipes").fetchall() == [(key,)]
print("PASS: exact mobile SQL preserves legacy, unrelated art, spoof URLs, private copies, and no-omission/replay")
