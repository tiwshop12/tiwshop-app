CREATE TABLE IF NOT EXISTS licenses (
  code TEXT PRIMARY KEY,
  kind TEXT NOT NULL,        -- 1d/3d/7d/15d/30d/1y/perm
  customer TEXT, phone TEXT, note TEXT,
  device TEXT,               -- เครื่องที่ผูก (NULL = ยังไม่เปิดใช้)
  activated_at INTEGER,      -- เวลาเปิดใช้ครั้งแรก (epoch)
  expires_at INTEGER,        -- เวลาหมดอายุ (epoch, NULL = ถาวร)
  status TEXT DEFAULT 'active',
  created_at INTEGER
);
