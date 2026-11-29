-- ============================================================
-- KURO POS — Migration 034: วัตถุดิบที่ "เก็บเป็นน้ำหนัก แต่ครัวหยิบใส่จานเป็นชิ้น"
-- ------------------------------------------------------------
-- ต้องรันหลัง 033_remove_order_limit.sql
-- รันซ้ำได้ (IF NOT EXISTS / CREATE OR REPLACE / DROP ... IF EXISTS) อยู่ใน Transaction เดียว
--
-- ผู้ใช้ตัดสินใจ (26 พ.ย. 2026):
--   - นับสต็อก / รับของเข้า / ของเสีย เป็นน้ำหนักเสมอ (หน้าจอกรอกเป็น kg — ฐานข้อมูลเก็บเป็น g เหมือนเดิม)
--   - ของบางอย่างครัวหยิบใส่จานเป็นชิ้น (กุ้ง 4 ตัว, ลูกชิ้น 10 ลูก) → สูตร BOM กรอกเป็น "จำนวนชิ้น"
--     แล้วแปลงเป็นกรัมด้วย "น้ำหนักเฉลี่ยต่อชิ้น" (ค่าประมาณ — ส่วนที่คลาดจะถูกปรับตอนนับสต็อกเปิด/ปิดร้าน)
--
-- สิ่งที่เพิ่ม:
--   1) ingredients.piece_unit       ชื่อหน่วยชิ้น เช่น ตัว / ลูก / ชิ้น (NULL = ไม่ได้หยิบเป็นชิ้น)
--      ingredients.grams_per_piece  น้ำหนักเฉลี่ยต่อชิ้น (กรัม) — ต้องมีคู่กับ piece_unit เสมอ
--   2) menu_ingredients.piece_count จำนวนชิ้นต่อจาน (NULL = สูตรกรอกเป็นกรัมตรงๆ)
--   3) Trigger: quantity_required (กรัม) = piece_count × grams_per_piece อัตโนมัติ
--      → trigger ตัดสต็อก / ปิดเมนูอัตโนมัติ (001, 002, 024) ใช้ quantity_required ต่อได้โดยไม่ต้องแก้
--      แก้น้ำหนักต่อชิ้นของวัตถุดิบ → สูตรทุกเมนูที่ใช้วัตถุดิบนั้นคำนวณกรัมใหม่ให้เอง
-- ============================================================

BEGIN;

-- ------------------------------------------------------------
-- 1) คอลัมน์ใหม่
-- ------------------------------------------------------------
ALTER TABLE ingredients ADD COLUMN IF NOT EXISTS piece_unit VARCHAR(20);
ALTER TABLE ingredients ADD COLUMN IF NOT EXISTS grams_per_piece NUMERIC(10,3);

ALTER TABLE ingredients DROP CONSTRAINT IF EXISTS ingredients_grams_per_piece_check;
ALTER TABLE ingredients ADD CONSTRAINT ingredients_grams_per_piece_check
    CHECK (grams_per_piece IS NULL OR grams_per_piece > 0);

-- หน่วยชิ้นกับน้ำหนักต่อชิ้นต้องมีคู่กัน และใช้ได้เฉพาะวัตถุดิบที่เก็บเป็นกรัม
ALTER TABLE ingredients DROP CONSTRAINT IF EXISTS ingredients_piece_pair_check;
ALTER TABLE ingredients ADD CONSTRAINT ingredients_piece_pair_check
    CHECK (
        (piece_unit IS NULL AND grams_per_piece IS NULL)
        OR (piece_unit IS NOT NULL AND grams_per_piece IS NOT NULL AND unit = 'g')
    );

COMMENT ON COLUMN ingredients.piece_unit IS 'หน่วยที่ครัวหยิบใส่จาน เช่น ตัว/ลูก/ชิ้น (NULL = ไม่ได้หยิบเป็นชิ้น) — ใช้ได้เฉพาะ unit = g';
COMMENT ON COLUMN ingredients.grams_per_piece IS 'น้ำหนักเฉลี่ยต่อ 1 ชิ้น (กรัม) ใช้แปลงสูตร BOM จากจำนวนชิ้นเป็นกรัม';

ALTER TABLE menu_ingredients ADD COLUMN IF NOT EXISTS piece_count NUMERIC(10,3);
ALTER TABLE menu_ingredients DROP CONSTRAINT IF EXISTS menu_ingredients_piece_count_check;
ALTER TABLE menu_ingredients ADD CONSTRAINT menu_ingredients_piece_count_check
    CHECK (piece_count IS NULL OR piece_count > 0);

COMMENT ON COLUMN menu_ingredients.piece_count IS 'จำนวนชิ้นต่อจาน (NULL = กรอกเป็นกรัม) — quantity_required คำนวณจาก piece_count × ingredients.grams_per_piece อัตโนมัติ';

-- ------------------------------------------------------------
-- 2) สูตร BOM: กรอกเป็นชิ้น → คำนวณกรัมให้เอง
--    วัตถุดิบไม่ได้ตั้งน้ำหนักต่อชิ้น → ไม่รับค่าเป็นชิ้น (ล้าง piece_count ใช้กรัมที่ส่งมา)
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_bom_piece_to_grams()
RETURNS TRIGGER AS $$
DECLARE
    v_grams_per_piece NUMERIC(10,3);
BEGIN
    IF NEW.piece_count IS NOT NULL THEN
        SELECT grams_per_piece INTO v_grams_per_piece
        FROM public.ingredients WHERE id = NEW.ingredient_id;

        IF v_grams_per_piece IS NULL THEN
            NEW.piece_count := NULL;
        ELSE
            NEW.quantity_required := round(NEW.piece_count * v_grams_per_piece, 3);
        END IF;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

DROP TRIGGER IF EXISTS trg_bom_piece_to_grams ON menu_ingredients;
CREATE TRIGGER trg_bom_piece_to_grams
    BEFORE INSERT OR UPDATE OF piece_count, quantity_required, ingredient_id ON menu_ingredients
    FOR EACH ROW EXECUTE FUNCTION fn_bom_piece_to_grams();

-- ------------------------------------------------------------
-- 3) แก้น้ำหนักต่อชิ้น / เลิกหยิบเป็นชิ้น → คำนวณสูตรที่ใช้วัตถุดิบนี้ใหม่
--    เลิกหยิบเป็นชิ้น: สูตรคงกรัมเดิมไว้ แค่ล้างจำนวนชิ้น
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_ingredient_piece_weight_changed()
RETURNS TRIGGER AS $$
BEGIN
    IF NEW.grams_per_piece IS NULL THEN
        UPDATE public.menu_ingredients SET piece_count = NULL
        WHERE ingredient_id = NEW.id AND piece_count IS NOT NULL;
    ELSE
        UPDATE public.menu_ingredients
        SET quantity_required = round(piece_count * NEW.grams_per_piece, 3)
        WHERE ingredient_id = NEW.id AND piece_count IS NOT NULL;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

DROP TRIGGER IF EXISTS trg_ingredient_piece_weight_changed ON ingredients;
CREATE TRIGGER trg_ingredient_piece_weight_changed
    AFTER UPDATE OF grams_per_piece ON ingredients
    FOR EACH ROW
    WHEN (OLD.grams_per_piece IS DISTINCT FROM NEW.grams_per_piece)
    EXECUTE FUNCTION fn_ingredient_piece_weight_changed();

-- ฟังก์ชัน trigger ไม่ต้องให้ใครเรียกตรง
REVOKE ALL ON FUNCTION fn_bom_piece_to_grams() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_ingredient_piece_weight_changed() FROM PUBLIC, anon, authenticated;

COMMIT;
