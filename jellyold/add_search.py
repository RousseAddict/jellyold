import shutil

pbxproj = "/Users/srv-admin/Documents/ios6-app/jellyold/jellyold/jellyold.xcodeproj/project.pbxproj"
shutil.copyfile(pbxproj, pbxproj + ".bak")
with open(pbxproj, "r") as f:
    content = f.read()

def insert(anchor, line):
    global content
    assert content.count(anchor) == 1, "anchor not unique: " + anchor
    content = content.replace(anchor, anchor + "\n" + line)

# Search (SearchVC, SearchResultsVC) and Home's top-left menu (DropdownMenu): BB31.
sources = [("BB310001", "BB310002", "SearchVC.swift"),
           ("BB310003", "BB310004", "SearchResultsVC.swift"),
           ("BB310005", "BB310006", "DropdownMenu.swift")]
for ref, build, name in sources:
    if ref in content:
        print("already present, skipping: " + name); continue
    content = content.replace("/* End PBXBuildFile section */",
        f"\t\t{build} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref} /* {name} */; }};\n/* End PBXBuildFile section */")
    content = content.replace("/* End PBXFileReference section */",
        f"\t\t{ref} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = {name}; sourceTree = \"<group>\"; }};\n/* End PBXFileReference section */")
    insert("\t\t\t\tBB260003 /* HomeVC.swift */,", f"\t\t\t\t{ref} /* {name} */,")
    insert("\t\t\t\tBB260004 /* HomeVC.swift in Sources */,", f"\t\t\t\t{build} /* {name} in Sources */,")

# Nav bar icons (Phosphor magnifying-glass and list, white 20pt), loose PNGs like the others.
images = ["search.png", "search@2x.png", "menu.png", "menu@2x.png"]
for i, name in enumerate(images):
    ref, build = "BB3100%02d" % (11 + i * 2), "BB3100%02d" % (12 + i * 2)
    if ref in content:
        print("already present, skipping: " + name); continue
    content = content.replace("/* End PBXBuildFile section */",
        f"\t\t{build} /* {name} in Resources */ = {{isa = PBXBuildFile; fileRef = {ref} /* {name} */; }};\n/* End PBXBuildFile section */")
    content = content.replace("/* End PBXFileReference section */",
        f"\t\t{ref} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = image.png; path = \"{name}\"; sourceTree = \"<group>\"; }};\n/* End PBXFileReference section */")
    insert("\t\t\t\tBB150001 /* Logo@2x.png */,", f"\t\t\t\t{ref} /* {name} */,")
    insert("\t\t\t\tBB150002 /* Logo@2x.png in Resources */,", f"\t\t\t\t{build} /* {name} in Resources */,")

with open(pbxproj, "w") as f:
    f.write(content)
print("pbxproj updated")
