"""Run a trusted SQLite solution on a fixture from stdin."""
import json
import sqlite3
import sys

if __name__ == "__main__":
    query = SQL if "SQL" in globals() else open(sys.argv[1], encoding="utf8").read()
    data = json.load(sys.stdin)
    db = sqlite3.connect(":memory:")
    db.execute("CREATE TABLE regions(region TEXT PRIMARY KEY)")
    db.execute("CREATE TABLE orders(id INTEGER, region TEXT, cents INTEGER, state TEXT)")
    db.executemany("INSERT INTO regions VALUES (?)", [(r,) for r in data["regions"]])
    db.executemany("INSERT INTO orders VALUES (?,?,?,?)", data["orders"])
    db.execute("PRAGMA query_only=ON")
    print(json.dumps(dict(rows=db.execute(query).fetchmany(len(data["regions"])+1))))
