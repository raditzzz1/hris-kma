-- ============================================================
-- FASE 26 — ROLE "MANAGER", "FINANCE", "BOD" + REIMBURSE KARYAWAN
-- Jalankan di Supabase: SQL Editor > New Query
-- ============================================================
-- ISI
--   1. Role baru `manager`, di antara HR Admin dan karyawan. BUKAN role
--      manager lama (dihapus 2026-07-10); semua policy lamanya sudah tidak ada,
--      dan fungsi is_manager() yang tersisa tidak dipakai policy mana pun.
--      Role baru `finance`: mentransfer dan menandai reimburse sudah dibayar.
--      Role baru `bod`: menyetujui reimburse mulai Rp2 juta. BUKAN karyawan
--      operasional, jadi tidak dihitung di absensi, cuti, payroll, laporan.
--      Hak tambahan ketiganya hanya di reimburse. Semua policy lain mengecek
--      tepat 'hr_admin', jadi di luar itu mereka tetap karyawan biasa (tak
--      bisa melihat gaji atau data orang lain).
--   2. Tabel reimburse + riwayat keputusannya.
--   3. Penyimpanan bukti yang PRIVAT.
--
-- ALUR
--   di bawah Rp2 juta : menunggu -> disetujui -> dibayar
--   Rp2 juta ke atas  : menunggu -> menunggu_bod -> disetujui -> dibayar
--            -> ditolak (alasan wajib; bisa kapan saja sebelum dibayar)
--            -> dibatalkan (oleh pemohon, selama masih menunggu)
--   dibayar  -> disetujui (batal bayar, alasan wajib)
--   Manager menyetujui, Finance membayar, HR Admin bisa keduanya (cadangan).
--   BoD, Rp2 juta ke atas: satu persetujuan cukup; baru ditolak bila SEMUA BoD
--   aktif menolak. Di bawah itu BoD tak perlu menyetujui, tetapi satu BoD boleh
--   menolak selama belum dibayar (veto).
--   Finance hanya bisa menolak yang SUDAH disetujui (mis. rekening salah).
--
-- SIAPA YANG BERHAK hanya ditentukan di bagian 2. Kalau nanti jalurnya
-- berubah, ubah dua fungsi di sana (dan daftar role di dashboard.html).
--
-- Tidak ada policy INSERT/UPDATE/DELETE di kedua tabel: semua penulisan lewat
-- fungsi, supaya total, status, dan riwayat tak bisa dikarang lewat API.
--
-- Aman dijalankan berulang. Jalankan SEBELUM halaman reimburse.html tayang.
-- ============================================================


-- ============================================================
-- 1. ROLE BARU
-- ============================================================
ALTER TABLE karyawan DROP CONSTRAINT IF EXISTS karyawan_role_check;
ALTER TABLE karyawan ADD  CONSTRAINT karyawan_role_check
  CHECK (role IN ('karyawan', 'finance', 'manager', 'bod', 'hr_admin'));

-- BoD bukan karyawan operasional: jangan ikut dihitung di statistik foto.
CREATE OR REPLACE FUNCTION public.statistik_foto_profil()
RETURNS TABLE (total BIGINT, sudah BIGINT)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  SELECT COUNT(*)::BIGINT,
         COUNT(*) FILTER (WHERE foto_url IS NOT NULL AND btrim(foto_url) <> '')::BIGINT
    FROM karyawan
   WHERE status = 'aktif' AND role IS DISTINCT FROM 'bod';
$$;


-- ============================================================
-- 2. SIAPA YANG BERHAK
-- ============================================================
CREATE OR REPLACE FUNCTION public.boleh_setujui_reimburse ()
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.karyawan
     WHERE id = auth.uid() AND status = 'aktif'
       AND role IN ('manager', 'hr_admin'));
$$;

CREATE OR REPLACE FUNCTION public.boleh_bayar_reimburse ()
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.karyawan
     WHERE id = auth.uid() AND status = 'aktif'
       AND role IN ('finance', 'hr_admin'));
$$;

CREATE OR REPLACE FUNCTION public.bod_reimburse ()
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.karyawan
     WHERE id = auth.uid() AND status = 'aktif' AND role = 'bod');
$$;

-- Mulai nominal ini wajib disetujui BoD. Satu-satunya tempat mengubahnya.
CREATE OR REPLACE FUNCTION public.batas_bod_reimburse ()
RETURNS BIGINT LANGUAGE sql IMMUTABLE AS $$ SELECT 2000000::BIGINT; $$;

-- Boleh melihat semua pengajuan = punya salah satu hak di atas.
CREATE OR REPLACE FUNCTION public.petugas_reimburse ()
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  SELECT public.boleh_setujui_reimburse() OR public.boleh_bayar_reimburse() OR public.bod_reimburse();
$$;

-- JANGAN cabut EXECUTE petugas_reimburse() dari authenticated: policy di bawah
-- menjalankannya sebagai pengguna yang mengakses.


-- ============================================================
-- 3. TABEL
-- ============================================================
CREATE TABLE IF NOT EXISTS reimburse (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  nomor           TEXT NOT NULL UNIQUE,              -- RMB-2026-0001
  id_kirim        UUID NOT NULL UNIQUE,              -- cegah pengajuan ganda
  -- Nama & divisi disalin: catatan uang harus tetap terbaca walau
  -- karyawannya nanti dihapus atau pindah divisi.
  karyawan_id     UUID REFERENCES karyawan(id) ON DELETE SET NULL,
  nama_pemohon    TEXT NOT NULL,
  email_pemohon   TEXT,                              -- untuk kabar "sudah dibayar"
  divisi_pemohon  TEXT,
  kategori        TEXT NOT NULL
                  CHECK (kategori IN ('transport', 'operasional', 'kesehatan', 'lainnya')),
  tanggal         DATE NOT NULL,                     -- tanggal uangnya keluar
  keperluan       TEXT NOT NULL,
  rincian         JSONB NOT NULL,                    -- [{deskripsi, nominal}]
  total           BIGINT NOT NULL CHECK (total > 0),
  bank            TEXT NOT NULL,
  no_rekening     TEXT NOT NULL,
  nama_rekening   TEXT NOT NULL,
  bukti           JSONB NOT NULL,                    -- [{path, nama}]
  status          TEXT NOT NULL DEFAULT 'menunggu'
                  CHECK (status IN ('menunggu', 'menunggu_bod', 'disetujui', 'ditolak', 'dibayar', 'dibatalkan')),
  penolak_bod     UUID[] NOT NULL DEFAULT '{}',      -- BoD yang sudah menolak
  dibayar_pada    TIMESTAMPTZ,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_reimburse_karyawan ON reimburse (karyawan_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_reimburse_status   ON reimburse (status);

CREATE TABLE IF NOT EXISTS reimburse_riwayat (
  id            BIGSERIAL PRIMARY KEY,
  reimburse_id  UUID NOT NULL REFERENCES reimburse(id) ON DELETE CASCADE,
  waktu         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  aktor_id      UUID,
  aktor_nama    TEXT NOT NULL,
  aksi          TEXT NOT NULL,
  catatan       TEXT
);
CREATE INDEX IF NOT EXISTS idx_reimburse_riwayat ON reimburse_riwayat (reimburse_id, id);

ALTER TABLE reimburse         ENABLE ROW LEVEL SECURITY;
ALTER TABLE reimburse_riwayat ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS reimburse_baca ON reimburse;
CREATE POLICY reimburse_baca ON reimburse
  FOR SELECT TO authenticated
  USING (karyawan_id = auth.uid() OR public.petugas_reimburse());

-- Subquery ini ikut tersaring policy di atas, jadi aturannya cukup satu.
DROP POLICY IF EXISTS reimburse_riwayat_baca ON reimburse_riwayat;
CREATE POLICY reimburse_riwayat_baca ON reimburse_riwayat
  FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM reimburse r WHERE r.id = reimburse_id));

DROP TRIGGER IF EXISTS reimburse_updated_at ON reimburse;
CREATE TRIGGER reimburse_updated_at BEFORE UPDATE ON reimburse
  FOR EACH ROW EXECUTE FUNCTION public.update_updated_at();

-- Masuk juga ke Log Aktivitas (fungsi fase20, dipakai apa adanya).
DROP TRIGGER IF EXISTS trg_log_reimburse ON reimburse;
CREATE TRIGGER trg_log_reimburse AFTER UPDATE OR DELETE ON reimburse
  FOR EACH ROW EXECUTE FUNCTION public.catat_aktivitas();


-- ============================================================
-- 4. BUKTI (bucket PRIVAT, dibuka lewat signed URL)
-- ============================================================
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('bukti-reimburse', 'bukti-reimburse', false, 5242880,
        ARRAY['application/pdf', 'image/jpeg', 'image/png'])
ON CONFLICT (id) DO UPDATE
  SET public = false,
      file_size_limit = EXCLUDED.file_size_limit,
      allowed_mime_types = EXCLUDED.allowed_mime_types;

CREATE OR REPLACE FUNCTION public.bukti_reimburse_terpakai (p_path TEXT)
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  SELECT EXISTS (SELECT 1 FROM public.reimburse
                  WHERE bukti @> jsonb_build_array(jsonb_build_object('path', p_path)));
$$;

DROP POLICY IF EXISTS "bukti_reimburse_baca" ON storage.objects;
CREATE POLICY "bukti_reimburse_baca" ON storage.objects
  FOR SELECT TO authenticated USING (
    bucket_id = 'bukti-reimburse'
    AND ((storage.foldername(name))[1] = auth.uid()::text OR public.petugas_reimburse()));

DROP POLICY IF EXISTS "bukti_reimburse_unggah" ON storage.objects;
CREATE POLICY "bukti_reimburse_unggah" ON storage.objects
  FOR INSERT TO authenticated WITH CHECK (
    bucket_id = 'bukti-reimburse'
    AND (storage.foldername(name))[1] = auth.uid()::text);

-- Pemohon hanya bisa menghapus berkas yang BELUM dipakai pengajuan (sisa
-- kiriman gagal). Tidak ada policy UPDATE: bukti yang sudah diajukan tak bisa
-- ditukar sesudah disetujui.
DROP POLICY IF EXISTS "bukti_reimburse_hapus" ON storage.objects;
CREATE POLICY "bukti_reimburse_hapus" ON storage.objects
  FOR DELETE TO authenticated USING (
    bucket_id = 'bukti-reimburse'
    AND (storage.foldername(name))[1] = auth.uid()::text
    AND NOT public.bukti_reimburse_terpakai(name));


-- ============================================================
-- 5. MENGAJUKAN
-- ============================================================
CREATE OR REPLACE FUNCTION public.ajukan_reimburse (p JSONB)
RETURNS TEXT                                          -- nomor pengajuan
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
  v_uid     UUID := auth.uid();
  v_hari    DATE := (NOW() AT TIME ZONE 'Asia/Jakarta')::DATE;
  v_awalan  TEXT := 'RMB-' || to_char(NOW() AT TIME ZONE 'Asia/Jakarta', 'YYYY') || '-';
  v_nama    TEXT;
  v_email   TEXT;
  v_divisi  TEXT;
  v_nomor   TEXT;
  v_id      UUID;
  v_id_kirim UUID;
  v_tanggal DATE;
  v_x       JSONB;
  v_rincian JSONB := '[]';
  v_bukti   JSONB := '[]';
  v_total   BIGINT := 0;
  v_teks    TEXT;
BEGIN
  SELECT k.nama_lengkap, k.email, d.nama INTO v_nama, v_email, v_divisi
    FROM karyawan k LEFT JOIN divisi d ON d.id = k.divisi_id
   WHERE k.id = v_uid AND k.status = 'aktif';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Hanya karyawan aktif yang bisa mengajukan reimburse.';
  END IF;

  -- Satu per satu: nomor tak kembar, dan tombol yang terkirim dua kali
  -- mengembalikan pengajuan yang sama.
  PERFORM pg_advisory_xact_lock(hashtext('reimburse_nomor'));
  v_id_kirim := (p ->> 'id_kirim')::UUID;
  IF v_id_kirim IS NULL THEN RAISE EXCEPTION 'ID kirim kosong. Muat ulang halaman.'; END IF;
  SELECT nomor INTO v_nomor FROM reimburse WHERE id_kirim = v_id_kirim AND karyawan_id = v_uid;
  IF FOUND THEN RETURN v_nomor; END IF;

  v_tanggal := (p ->> 'tanggal')::DATE;
  IF v_tanggal IS NULL OR v_tanggal > v_hari THEN
    RAISE EXCEPTION 'Tanggal pengeluaran belum diisi atau melewati hari ini.';
  END IF;
  IF length(btrim(COALESCE(p ->> 'keperluan', ''))) NOT BETWEEN 1 AND 1000 THEN
    RAISE EXCEPTION 'Keperluan wajib diisi, maksimal 1000 karakter.';
  END IF;
  IF length(btrim(COALESCE(p ->> 'bank', ''))) NOT BETWEEN 1 AND 60
  OR length(btrim(COALESCE(p ->> 'nama_rekening', ''))) NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION 'Bank dan nama pemilik rekening wajib diisi.';
  END IF;
  IF COALESCE(p ->> 'no_rekening', '') !~ '^[0-9]{5,25}$' THEN
    RAISE EXCEPTION 'Nomor rekening harus 5 sampai 25 angka.';
  END IF;

  -- Rincian: total SELALU dihitung di sini, bukan diterima dari halaman.
  IF jsonb_typeof(p -> 'rincian') IS DISTINCT FROM 'array'
  OR jsonb_array_length(p -> 'rincian') NOT BETWEEN 1 AND 30 THEN
    RAISE EXCEPTION 'Isi 1 sampai 30 rincian.';
  END IF;
  FOR v_x IN SELECT * FROM jsonb_array_elements(p -> 'rincian') LOOP
    v_teks := btrim(COALESCE(v_x ->> 'deskripsi', ''));
    IF length(v_teks) NOT BETWEEN 1 AND 200 THEN
      RAISE EXCEPTION 'Deskripsi rincian wajib diisi, maksimal 200 karakter.';
    END IF;
    IF COALESCE(v_x ->> 'nominal', '') !~ '^[1-9][0-9]{0,11}$' THEN
      RAISE EXCEPTION 'Nominal rincian harus angka bulat lebih dari 0.';
    END IF;
    v_total   := v_total + (v_x ->> 'nominal')::BIGINT;
    v_rincian := v_rincian || jsonb_build_array(
      jsonb_build_object('deskripsi', v_teks, 'nominal', (v_x ->> 'nominal')::BIGINT));
  END LOOP;

  -- Bukti: harus benar-benar ada, milik pemohon, dan belum pernah dipakai.
  IF jsonb_typeof(p -> 'bukti') IS DISTINCT FROM 'array'
  OR jsonb_array_length(p -> 'bukti') NOT BETWEEN 1 AND 10 THEN
    RAISE EXCEPTION 'Lampirkan 1 sampai 10 bukti.';
  END IF;
  FOR v_x IN SELECT * FROM jsonb_array_elements(p -> 'bukti') LOOP
    v_teks := COALESCE(v_x ->> 'path', '');
    IF split_part(v_teks, '/', 1) <> v_uid::TEXT
    OR NOT EXISTS (SELECT 1 FROM storage.objects
                    WHERE bucket_id = 'bukti-reimburse' AND name = v_teks) THEN
      RAISE EXCEPTION 'Bukti tidak ditemukan. Unggah ulang.';
    END IF;
    IF public.bukti_reimburse_terpakai(v_teks) THEN
      RAISE EXCEPTION 'Bukti ini sudah dipakai di pengajuan lain.';
    END IF;
    v_bukti := v_bukti || jsonb_build_array(jsonb_build_object(
      'path', v_teks, 'nama', left(COALESCE(v_x ->> 'nama', 'Bukti'), 150)));
  END LOOP;

  SELECT v_awalan || lpad((COALESCE(MAX(substr(nomor, length(v_awalan) + 1)::INT), 0) + 1)::TEXT, 4, '0')
    INTO v_nomor FROM reimburse WHERE nomor LIKE v_awalan || '%';

  INSERT INTO reimburse (nomor, id_kirim, karyawan_id, nama_pemohon, email_pemohon, divisi_pemohon, kategori,
                         tanggal, keperluan, rincian, total, bank, no_rekening, nama_rekening, bukti)
  VALUES (v_nomor, v_id_kirim, v_uid, v_nama, v_email, v_divisi, p ->> 'kategori',
          v_tanggal, btrim(p ->> 'keperluan'), v_rincian, v_total,
          btrim(p ->> 'bank'), p ->> 'no_rekening', btrim(p ->> 'nama_rekening'), v_bukti)
  RETURNING id INTO v_id;

  INSERT INTO reimburse_riwayat (reimburse_id, aktor_id, aktor_nama, aksi)
  VALUES (v_id, v_uid, v_nama, 'diajukan');
  RETURN v_nomor;
END;
$$;


-- ============================================================
-- 6. MEMUTUSKAN
-- ============================================================
CREATE OR REPLACE FUNCTION public.putuskan_reimburse (p_id UUID, p_aksi TEXT, p_catatan TEXT DEFAULT NULL)
RETURNS TEXT                                          -- status baru
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
  v_uid     UUID := auth.uid();
  v_r       reimburse%ROWTYPE;
  v_nama    TEXT;
  v_catatan TEXT := NULLIF(btrim(COALESCE(p_catatan, '')), '');
  v_baru    TEXT;
  v_bod     BOOLEAN := public.bod_reimburse();
  v_besar   BOOLEAN;   -- wajib BoD?
  v_penolak UUID[];
BEGIN
  SELECT nama_lengkap INTO v_nama FROM karyawan WHERE id = v_uid AND status = 'aktif';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Akun tidak aktif.' USING ERRCODE = 'insufficient_privilege';
  END IF;

  -- FOR UPDATE: dua petugas yang menekan bersamaan diproses bergantian.
  SELECT * INTO v_r FROM reimburse WHERE id = p_id FOR UPDATE;
  -- Pesannya sama untuk "tidak ada" dan "bukan hak Anda".
  IF v_r.id IS NULL
  OR (v_r.karyawan_id IS DISTINCT FROM v_uid AND NOT public.petugas_reimburse()) THEN
    RAISE EXCEPTION 'Pengajuan tidak ditemukan.' USING ERRCODE = 'insufficient_privilege';
  END IF;

  v_besar   := v_r.total >= public.batas_bod_reimburse();
  v_penolak := v_r.penolak_bod;

  IF p_aksi = 'batal' THEN
    IF v_r.karyawan_id IS DISTINCT FROM v_uid THEN
      RAISE EXCEPTION 'Hanya pemohon yang bisa membatalkan pengajuannya.' USING ERRCODE = 'insufficient_privilege';
    END IF;
  ELSE
    IF v_r.karyawan_id = v_uid THEN
      RAISE EXCEPTION 'Reimburse milik sendiri harus diputuskan petugas lain.' USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF NOT ((p_aksi = 'setuju' AND (CASE WHEN v_r.status = 'menunggu_bod' THEN v_bod
                                         ELSE public.boleh_setujui_reimburse() END))
         OR (p_aksi = 'tolak'  AND (public.boleh_setujui_reimburse()
              OR (v_r.status = 'disetujui' AND public.boleh_bayar_reimburse())
              OR (v_bod AND (v_r.status = 'menunggu_bod' OR NOT v_besar))))
         OR (p_aksi IN ('bayar', 'batal_bayar') AND public.boleh_bayar_reimburse())) THEN
      RAISE EXCEPTION 'Anda tidak berhak melakukan tindakan ini.' USING ERRCODE = 'insufficient_privilege';
    END IF;
  END IF;

  v_baru := CASE
    WHEN p_aksi = 'batal'       AND v_r.status = 'menunggu'                  THEN 'dibatalkan'
    WHEN p_aksi = 'setuju'      AND v_r.status = 'menunggu'                  THEN CASE WHEN v_besar THEN 'menunggu_bod' ELSE 'disetujui' END
    WHEN p_aksi = 'setuju'      AND v_r.status = 'menunggu_bod'              THEN 'disetujui'
    WHEN p_aksi = 'tolak'       AND v_r.status IN ('menunggu', 'menunggu_bod', 'disetujui') THEN 'ditolak'
    WHEN p_aksi = 'bayar'       AND v_r.status = 'disetujui'                 THEN 'dibayar'
    WHEN p_aksi = 'batal_bayar' AND v_r.status = 'dibayar'                   THEN 'disetujui'
  END;
  IF v_baru IS NULL THEN
    RAISE EXCEPTION 'Status pengajuan sekarang "%". Muat ulang halaman.', v_r.status;
  END IF;
  IF p_aksi IN ('tolak', 'batal_bayar') AND v_catatan IS NULL THEN
    RAISE EXCEPTION 'Alasan wajib diisi.';
  END IF;
  IF length(v_catatan) > 500 THEN RAISE EXCEPTION 'Catatan maksimal 500 karakter.'; END IF;

  -- Suara menolak BoD: baru menjadi 'ditolak' bila tak ada lagi BoD aktif lain
  -- yang belum menolak. BoD yang sudah menolak masih boleh berubah menyetujui.
  IF v_bod AND p_aksi = 'tolak' AND v_r.status = 'menunggu_bod' THEN
    IF v_uid = ANY (v_penolak) THEN
      RAISE EXCEPTION 'Anda sudah menolak. Masih menunggu keputusan BoD lainnya.';
    END IF;
    v_penolak := v_penolak || v_uid;
    IF EXISTS (SELECT 1 FROM karyawan
                WHERE role = 'bod' AND status = 'aktif'
                  AND id <> ALL (v_penolak) AND id IS DISTINCT FROM v_r.karyawan_id) THEN
      v_baru := 'menunggu_bod';
    END IF;
  END IF;

  UPDATE reimburse
     SET status = v_baru, penolak_bod = v_penolak, dibayar_pada = CASE WHEN v_baru = 'dibayar' THEN NOW() END
   WHERE id = p_id;
  INSERT INTO reimburse_riwayat (reimburse_id, aktor_id, aktor_nama, aksi, catatan)
  VALUES (p_id, v_uid, v_nama,
          CASE WHEN p_aksi = 'batal_bayar'       THEN 'pembayaran dibatalkan'
               WHEN v_bod AND p_aksi = 'setuju'  THEN 'disetujui BoD'
               WHEN v_bod AND p_aksi = 'tolak'   THEN 'ditolak BoD'
               WHEN p_aksi = 'setuju'            THEN 'disetujui'
               ELSE v_baru END, v_catatan);
  RETURN v_baru;
END;
$$;

-- Hak pemanggil, supaya halaman tidak menebak dari nama role.
CREATE OR REPLACE FUNCTION public.hak_reimburse ()
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  SELECT jsonb_build_object('setuju', public.boleh_setujui_reimburse(),
                            'bayar',  public.boleh_bayar_reimburse(),
                            'bod',    public.bod_reimburse(),
                            'batas_bod', public.batas_bod_reimburse());
$$;


-- ============================================================
-- 7. HAK PANGGIL: hanya yang sudah login
-- ============================================================
DO $$
DECLARE f TEXT;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'boleh_setujui_reimburse()', 'boleh_bayar_reimburse()', 'petugas_reimburse()', 'hak_reimburse()',
    'bod_reimburse()', 'batas_bod_reimburse()',
    'bukti_reimburse_terpakai(text)', 'ajukan_reimburse(jsonb)', 'putuskan_reimburse(uuid,text,text)'
  ] LOOP
    EXECUTE 'REVOKE EXECUTE ON FUNCTION public.' || f || ' FROM PUBLIC, anon';
    EXECUTE 'GRANT  EXECUTE ON FUNCTION public.' || f || ' TO authenticated';
  END LOOP;
END $$;
REVOKE ALL ON reimburse, reimburse_riwayat FROM anon, authenticated;
GRANT SELECT ON reimburse, reimburse_riwayat TO authenticated;


-- ============================================================
-- 8. PERIKSA: harus muncul 9 baris, semuanya anon=false & login=true
-- ============================================================
SELECT p.proname,
       has_function_privilege('anon',          p.oid, 'EXECUTE') AS anon,
       has_function_privilege('authenticated', p.oid, 'EXECUTE') AS login
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
 WHERE n.nspname = 'public' AND p.proname LIKE '%reimburse%'
 ORDER BY 1;
