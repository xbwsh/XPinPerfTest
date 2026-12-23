import sys
from xml.etree import ElementTree
from zipfile import ZipFile

with ZipFile(sys.argv[1]) as workbook:
    assert workbook.testzip() is None
    for part in workbook.namelist():
        ElementTree.fromstring(workbook.read(part))
    sheet = ElementTree.fromstring(workbook.read("xl/worksheets/sheet1.xml"))
    cells = {cell.attrib["r"]: "".join(cell.itertext()) for cell in sheet.iter() if cell.tag.endswith("}c")}
    assert cells["B1"] == "A&B 游戏"
    assert cells["G1"].startswith("XPinPerfTest")
    assert cells["D1"] == "com.example.my-game"
    assert int(cells["C13"]) == 1700000000000
    assert int(cells["B14"]) == 1000
    assert float(cells["AX13"]) == 2300 and "AX14" not in cells
    assert float(cells["J9"]) == 48 and float(cells["I13"]) == 48
    assert "G14" not in cells and float(cells["Q14"]) == 16 and float(cells["I14"]) == 48
    assert float(cells["A9"]) == float(cells["G13"]) == 60
    assert cells["A16"] == "Summary"
print("PASS: Excel cells, absolute time, missing readings and summary")

with ZipFile(sys.argv[2]) as workbook:
    sheet = ElementTree.fromstring(workbook.read("xl/worksheets/sheet1.xml"))
    cells = {cell.attrib["r"]: "".join(cell.itertext()) for cell in sheet.iter() if cell.tag.endswith("}c")}
    assert cells["F13"] == "双电芯 ×2 · 已删除 2 条采样" and cells["F15"] == "剪辑接点"
    assert cells["AX13"] == "2468.00"
    styles = {cell.attrib["r"]: cell.attrib.get("s") for cell in sheet.iter() if cell.tag.endswith("}c")}
    assert styles["AX13"] == styles["AG9"] == styles["AX19"] == styles["AX20"] == "2"
    assert int(cells["A15"]) == 3 and int(cells["B15"]) == 2000 and int(cells["C15"]) == 1700000004000
    assert float(cells["A9"]) == 60 and float(cells["J9"]) == 60 and float(cells["AG9"]) == 2468
    assert "I14" not in cells and float(cells["I15"]) == 60
    assert float(cells["AX13"]) == 2468 and "AX16" not in cells
    assert cells["A18"] == "Summary" and float(cells["Q19"]) == 24 and float(cells["AX20"]) == 2468
print("PASS: edited Excel rows, time splice, original capture timestamps, recomputed 1% Low and dual-cell mW")

with ZipFile(sys.argv[3]) as workbook:
    assert workbook.testzip() is None
    sheet = ElementTree.fromstring(workbook.read("xl/worksheets/sheet1.xml"))
    cells = {cell.attrib["r"]: "".join(cell.itertext()) for cell in sheet.iter() if cell.tag.endswith("}c")}
    assert cells["B1"] == "示例游戏" and cells["C1"] == "1.2.3" and cells["D1"] == "com.example.game.hw"
    assert cells["A5"] == "华为 测试机" and cells["B5"] == "DEV-01" and "HarmonyOS 7.0.0" in cells["C5"]
    assert "G13" not in cells and "Q13" not in cells
    assert float(cells["G14"]) == float(cells["A9"]) == float(cells["J9"]) == 120
    assert float(cells["Q14"]) == 40 and float(cells["AX13"]) == float(cells["AG9"]) == 4400
print("PASS: HarmonyOS workbook, model, version, actual frames, CPU, 1% Low and discharge mW")
