-- ============================================================
-- FASE 24 — SALDO CUTI: PERGANTIAN TAHUN & KARYAWAN BARU
-- Jalankan di Supabase: SQL Editor > New Query
-- ============================================================
-- Masalah yang ditutup:
--
--   Baris di saldo_cuti dikunci per (karyawan, jenis, tahun), dan satu-satunya
--   cara membuatnya selama ini adalah tombol "Atur Saldo" di halaman Cuti —
--   SATU ORANG SATU KALI ISI. Akibatnya:
--
--     a. Setiap 1 Januari saldo semua karyawan kosong sampai HR mengisinya
--        satu per satu (29 orang = 29 kali buka modal).
--     b. Karyawan baru tidak pernah punya saldo sampai HR ingat mengaturnya.
--        Sampai saat itu dia melihat "Saldo cuti belum diatur oleh HR".
--
--   Berkas ini menutup (b) di sisi database. Untuk (a) disediakan tombol
--   "Isi Saldo Massal" di halaman Cuti — lihat cuti.html.
--
-- Aman dijalankan berulang. Tidak menghapus atau menimpa data apa pun:
-- baris saldo yang sudah ada dibiarkan utuh (ON CONFLICT DO NOTHING).
-- ============================================================


-- ============================================================
-- 1. SALDO OTOMATIS UNTUK KARYAWAN BARU
-- ============================================================
-- Dipasang sebagai AFTER INSERT pada tabel karyawan.
--
-- TIGA HAL YANG SENGAJA DILAKUKAN DI SINI, jangan dihapus saat merapikan:
--
--   1. SET search_path = public, pg_temp
--      Tanpa ini, fungsi SECURITY DEFINER tidak menemukan tabelnya dan
--      pembuatan user gagal dengan "Database error creating new user".
--      Persis masalah yang pernah terjadi pada handle_new_user().
--
--   2. EXCEPTION WHEN OTHERS THEN RETURN NEW
--      Baris karyawan dibuat oleh handle_new_user() saat user diundang lewat
--      Supabase Auth. Kalau fungsi ini sampai melempar error, SELURUH
--      pembuatan user ikut gagal. Mengisi saldo cuti tidak pernah cukup
--      penting untuk menggagalkan pendaftaran karyawan — jadi kalau ada apa
--      pun yang salah, diamkan saja; HR masih bisa mengisi manual.
--
--   3. Fungsi ini TIDAK memanggil fungsi trigger lain.
--      Pernah ada kejadian absensi gagal total karena satu fungsi trigger
--      dibungkus fungsi trigger lain. INSERT ke saldo_cuti di bawah ini
--      memang akan membangunkan trigger log aktivitas milik saldo_cuti
--      (fase20) — itu wajar dan bukan pembungkusan.
--
CREATE OR REPLACE FUNCTION saldo_cuti_karyawan_baru ()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  hari_default INTEGER;
BEGIN
  -- Jumlah hari diambil dari pengaturan yang sama dengan yang dipakai
  -- generator kontrak PKWT, supaya saldo di sistem dan angka di kontrak
  -- tidak pernah berbeda. Kalau pengaturannya hilang, pakai 12.
  SELECT COALESCE(NULLIF(nilai, '')::INTEGER, 12) INTO hari_default
    FROM pengaturan WHERE kunci = 'cuti_tahunan_hari';
  hari_default := COALESCE(hari_default, 12);

  INSERT INTO saldo_cuti (karyawan_id, jenis_cuti_id, tahun, saldo_awal, terpakai)
  SELECT NEW.id, j.id, EXTRACT(YEAR FROM CURRENT_DATE)::INTEGER, hari_default, 0
    FROM jenis_cuti j
   WHERE j.pakai_saldo IS TRUE
     AND j.aktif       IS TRUE
  ON CONFLICT (karyawan_id, jenis_cuti_id, tahun) DO NOTHING;

  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  -- Lihat catatan nomor 2 di atas. Disengaja.
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_saldo_cuti_karyawan_baru ON karyawan;
CREATE TRIGGER trg_saldo_cuti_karyawan_baru
  AFTER INSERT ON karyawan
  FOR EACH ROW EXECUTE FUNCTION saldo_cuti_karyawan_baru();


-- ============================================================
-- 2. CARA MEMERIKSA
-- ============================================================
-- Jalankan setelah query di atas selesai.

-- 2a. Trigger terpasang? Harus mengembalikan 1 baris.
SELECT tgname AS trigger_terpasang
  FROM pg_trigger
 WHERE tgrelid = 'karyawan'::regclass
   AND tgname  = 'trg_saldo_cuti_karyawan_baru';

-- 2b. Siapa saja yang BELUM punya saldo tahun ini?
--     Inilah daftar yang akan diberesi tombol "Isi Saldo Massal" di
--     halaman Cuti. Kalau kosong, berarti semua karyawan aktif sudah punya.
SELECT k.nik, k.nama_lengkap, j.nama AS jenis_cuti
  FROM karyawan k
 CROSS JOIN jenis_cuti j
  LEFT JOIN saldo_cuti s
         ON s.karyawan_id   = k.id
        AND s.jenis_cuti_id = j.id
        AND s.tahun         = EXTRACT(YEAR FROM CURRENT_DATE)::INTEGER
 WHERE k.status      = 'aktif'
   AND j.pakai_saldo IS TRUE
   AND j.aktif       IS TRUE
   AND s.id IS NULL
 ORDER BY k.nik;

-- 2c. Jenis cuti mana yang memotong saldo? (biasanya hanya "Cuti Tahunan")
SELECT nama, kode, pakai_saldo, aktif FROM jenis_cuti ORDER BY nama;
