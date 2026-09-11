import sqlite3, yaml, json, sys, os, re

DB = "/Users/bege/Pictures/Lightroom/Catalogs/Lightroom 5 catalog/Lightroom Catalog-2-v13-3.lrcat"
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "smugmug_collections.yaml")
OUT_JSON = os.path.join(os.path.dirname(os.path.abspath(__file__)), "smugmug_collections.json")

con = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
con.row_factory = sqlite3.Row

collections = {r["id_local"]: dict(r) for r in con.execute(
    "SELECT id_local, name, parent, publishedUrl, remoteCollectionId, "
    "isDefaultCollection, systemOnly, creationId FROM AgLibraryPublishedCollection"
)}

# publish-service roots are AgLibraryPublishedCollection rows with parent IS NULL;
# root 42157 = "Börje Granberg" = the actual SmugMug service (smugmug.com + album.granberg.in CNAME)
SMUGMUG_ROOT_ID = 42157
service_roots = {SMUGMUG_ROOT_ID: collections[SMUGMUG_ROOT_ID]}

img_sql = """
SELECT
    img.id_local AS image_id,
    f.baseName || '.' || f.extension AS filename,
    fold.pathFromRoot AS folder_path,
    rf.absolutePath AS volume_path,
    rp.remoteId AS remote_id,
    rp.url AS remote_url,
    rp.publishCount AS publish_count,
    rp.photoNeedsUpdating AS needs_updating
FROM AgLibraryPublishedCollectionImage pci
JOIN Adobe_images img ON img.id_local = pci.image
JOIN AgLibraryFile f ON f.id_local = img.rootFile
JOIN AgLibraryFolder fold ON fold.id_local = f.folder
JOIN AgLibraryRootFolder rf ON rf.id_local = fold.rootFolder
LEFT JOIN AgRemotePhoto rp ON rp.collection = pci.collection AND rp.photo = img.id_local
WHERE pci.collection = ?
ORDER BY pci.positionInCollection
"""

def images_for(cid):
    out = []
    for r in con.execute(img_sql, (cid,)):
        r = dict(r)
        path = (r["volume_path"] or "") + (r["folder_path"] or "") + (r["filename"] or "")
        out.append({"path": path})
    return out

RULE_RE = re.compile(r"\{\s*(criteria\s*=.*?)\}", re.DOTALL)
FIELD_RE = re.compile(r'(\w+)\s*=\s*("(?:[^"\\]|\\.)*"|[-\d.]+)')

def parse_lua_value(raw):
    if raw.startswith('"'):
        return raw[1:-1]
    return float(raw) if "." in raw else int(raw)

def smart_expression_for(cid):
    rows = {r["owningModule"]: r["content"] for r in con.execute(
        "SELECT owningModule, content FROM AgLibraryPublishedCollectionContent WHERE collection=?", (cid,)
    )}
    filt = rows.get("ag.library.smart_collection") or ""
    rules = []
    for m in RULE_RE.finditer(filt):
        fields = {k: parse_lua_value(v) for k, v in FIELD_RE.findall(m.group(1))}
        rules.append(fields)
    combine_m = re.search(r'combine\s*=\s*"(\w+)"', filt)
    return {
        "rules": rules,
        "combine": combine_m.group(1) if combine_m else None,
        "sort_field": (rows.get("com.adobe.ag.library.sortType") or "").strip() or None,
        "sort_direction": (rows.get("com.adobe.ag.library.sortDirection") or "").strip() or None,
    }

def build_node(cid, name, creationId=None):
    node = {"name": name}
    if creationId == "com.adobe.ag.library.smart_collection.published":
        node["smart_expression"] = smart_expression_for(cid)
    else:
        imgs = images_for(cid)
        if imgs:
            node["photos"] = imgs
    children = [c for c in collections.values() if c["parent"] == cid]
    if children:
        node["children"] = [
            build_node(c["id_local"], c["name"], c["creationId"])
            for c in sorted(children, key=lambda x: x["name"] or "")
        ]
    return node

result = {"smugmug_publish_service": build_node(SMUGMUG_ROOT_ID, service_roots[SMUGMUG_ROOT_ID]["name"])}

with open(OUT, "w") as fh:
    yaml.dump(result, fh, allow_unicode=True, sort_keys=False, default_flow_style=False, width=float("inf"))

with open(OUT_JSON, "w") as fh:
    json.dump(result, fh, ensure_ascii=False, indent=1)

def count(node):
    nc, nphotos, nsmart = 1, len(node.get("photos", [])), int("smart_expression" in node)
    for ch in node.get("children", []):
        c2, p2, s2 = count(ch)
        nc += c2
        nphotos += p2
        nsmart += s2
    return nc, nphotos, nsmart

n_collections, n_photos, n_smart = count(result["smugmug_publish_service"])
print(f"wrote {OUT} and {OUT_JSON}")
print(f"collections={n_collections} photos_linked={n_photos} smart_collections={n_smart}")
