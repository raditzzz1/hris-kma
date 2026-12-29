-- supabase-fase27.sql — Reimburse menjadi Request Payment
--
-- Lanjutan supabase-fase26.sql (wajib sudah jalan). Aman dijalankan ulang.
-- Nama tabel & fungsi tetap "reimburse" supaya data dan tautan lama tetap jalan.
--
--   1. BoD menyetujui SEMUA nominal (batas dari Rp2 juta menjadi 0)
--   2. Transfer boleh dibagi ke beberapa rekening, jumlahnya harus pas
--   3. Email pemohon diisi di formulir
--   4. Tujuh kategori baru
--   5. Tiap bukti punya jenis (Quotation, Invoice, dan lain-lain)
--   6. Finance wajib melampirkan bukti transfer; pemohon bisa melihatnya
--
-- Jalankan ini SEBELUM push halamannya. Sesudah ini, JANGAN menjalankan fase26
-- lagi (aturan lamanya akan menimpa); bila terlanjur, jalankan ulang fase27.

BEGIN;

-- 1. Batas BoD. 0 = semua nominal. Isi angka lain bila kelak perlu batas lagi.
CREATE OR REPLACE FUNCTION public.batas_bod_reimburse ()
RETURNS BIGINT LANGUAGE sql IMMUTABLE AS $$ SELECT 0::BIGINT; $$;

-- 2. Kolom
ALTER TABLE reimburse ADD COLUMN IF NOT EXISTS rekening JSONB;
-- Pengajuan lama: satu rekening menerima seluruh total.
ALTER TABLE reimburse DISABLE TRIGGER USER;   -- jangan mengubah updated_at / mengisi log
UPDATE reimburse
   SET rekening = jsonb_build_array(jsonb_build_object(
         'bank', bank, 'no_rekening', no_rekening, 'nama_rekening', nama_rekening, 'nominal', total))
 WHERE rekening IS NULL;
ALTER TABLE reimburse ENABLE TRIGGER USER;
ALTER TABLE reimburse ALTER COLUMN rekening SET NOT NULL;
-- Tiga kolom fase26 ini tidak diisi lagi; dibiarkan sebagai catatan pengajuan lama.
ALTER TABLE reimburse ALTER COLUMN bank DROP NOT NULL,
                      ALTER COLUMN no_rekening DROP NOT NULL,
                      ALTER COLUMN nama_rekening DROP NOT NULL;

ALTER TABLE reimburse DROP CONSTRAINT IF EXISTS reimburse_kategori_check;
ALTER TABLE reimburse ADD  CONSTRAINT reimburse_kategori_check
  CHECK (kategori IN ('transport', 'operasional', 'kesehatan', 'lainnya',
                      'kol', 'affiliate', 'creative', 'live', 'crm', 'b2b', 'event_marketing'));

-- Bukti transfer menempel di riwayat, jadi tetap ada walau pembayarannya dibatalkan lalu diulang.
ALTER TABLE reimburse_riwayat ADD COLUMN IF NOT EXISTS lampiran JSONB;

-- 3. Berkas
CREATE OR REPLACE FUNCTION public.bukti_reimburse_terpakai (p_path TEXT)
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  SELECT EXISTS (SELECT 1 FROM public.reimburse
                  WHERE bukti @> jsonb_build_array(jsonb_build_object('path', p_path)))
      OR EXISTS (SELECT 1 FROM public.reimburse_riwayat
                  WHERE lampiran @> jsonb_build_array(jsonb_build_object('path', p_path)));
$$;

-- Bukti transfer ada di folder Finance; pemohon perlu izin khusus untuk membukanya.
CREATE OR REPLACE FUNCTION public.bukti_transfer_saya (p_path TEXT)
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  SELECT EXISTS (SELECT 1 FROM public.reimburse_riwayat h
                   JOIN public.reimburse r ON r.id = h.reimburse_id
                  WHERE r.karyawan_id = auth.uid()
                    AND h.lampiran @> jsonb_build_array(jsonb_build_object('path', p_path)));
$$;

DROP POLICY IF EXISTS "bukti_reimburse_baca" ON storage.objects;
CREATE POLICY "bukti_reimburse_baca" ON storage.objects
  FOR SELECT TO authenticated USING (
    bucket_id = 'bukti-reimburse'
    AND ((storage.foldername(name))[1] = auth.uid()::text
         OR public.petugas_reimburse() OR public.bukti_transfer_saya(name)));

-- Dipakai dari dalam ajukan_/putuskan_reimburse saja: berkas harus benar-benar
-- ada, milik pengirimnya, dan belum pernah dipakai.
CREATE OR REPLACE FUNCTION public.periksa_bukti_reimburse (p_bukti JSONB, p_uid UUID, p_jenis BOOLEAN)
RETURNS JSONB LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
  v_x     JSONB;
  v_path  TEXT;
  v_jenis TEXT;
  v_hasil JSONB := '[]';
BEGIN
  IF jsonb_typeof(p_bukti) IS DISTINCT FROM 'array'
  OR jsonb_array_length(p_bukti) NOT BETWEEN 1 AND 10 THEN
    RAISE EXCEPTION '%', CASE WHEN p_jenis THEN 'Lampirkan 1 sampai 10 bukti.'
                              ELSE 'Lampirkan 1 sampai 10 bukti transfer. Bila isiannya tidak ada, muat ulang halaman.' END;
  END IF;
  FOR v_x IN SELECT * FROM jsonb_array_elements(p_bukti) LOOP
    v_path  := COALESCE(v_x ->> 'path', '');
    v_jenis := btrim(COALESCE(v_x ->> 'jenis', ''));
    IF split_part(v_path, '/', 1) <> p_uid::TEXT
    OR NOT EXISTS (SELECT 1 FROM storage.objects
                    WHERE bucket_id = 'bukti-reimburse' AND name = v_path) THEN
      RAISE EXCEPTION 'Bukti tidak ditemukan. Unggah ulang.';
    END IF;
    IF public.bukti_reimburse_terpakai(v_path) THEN
      RAISE EXCEPTION 'Bukti ini sudah dipakai di pengajuan lain.';
    END IF;
    IF p_jenis AND length(v_jenis) NOT BETWEEN 1 AND 60 THEN
      RAISE EXCEPTION 'Jenis tiap bukti wajib diisi, maksimal 60 karakter.';
    END IF;
    v_hasil := v_hasil || jsonb_build_array(
      jsonb_build_object('path', v_path, 'nama', left(COALESCE(v_x ->> 'nama', 'Bukti'), 150))
      || CASE WHEN p_jenis THEN jsonb_build_object('jenis', v_jenis) ELSE '{}'::JSONB END);
  END LOOP;
  RETURN v_hasil;
END;
$$;

-- 4. Mengajukan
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
  v_bukti   JSONB;
  v_total   BIGINT := 0;
  v_teks    TEXT;
  v_rekening JSONB := '[]';
  v_dibagi  BIGINT := 0;
BEGIN
  SELECT k.nama_lengkap, d.nama INTO v_nama, v_divisi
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
    RAISE EXCEPTION 'Tanggal belum diisi atau melewati hari ini.';
  END IF;
  IF length(btrim(COALESCE(p ->> 'keperluan', ''))) NOT BETWEEN 1 AND 1000 THEN
    RAISE EXCEPTION 'Keperluan wajib diisi, maksimal 1000 karakter.';
  END IF;
  -- Halaman versi lama (sebelum fase27) belum mengirim daftar rekening.
  IF jsonb_typeof(p -> 'rekening') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Halaman ini sudah diperbarui. Muat ulang halaman, lalu isi lagi.';
  END IF;
  -- Satu alamat saja: koma dan spasi ditolak supaya tidak bisa menitipkan penerima lain.
  v_email := lower(btrim(COALESCE(p ->> 'email', '')));
  IF length(v_email) > 150 OR v_email !~ '^[^\s@,;<>"'']+@[^\s@,;<>"'']+\.[^\s@,;<>"'']{2,}$' THEN
    RAISE EXCEPTION 'Email pemohon belum diisi atau tidak benar.';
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

  -- Rekening tujuan: jumlah nominalnya harus pas dengan total, tidak lebih dan tidak kurang.
  IF jsonb_array_length(p -> 'rekening') NOT BETWEEN 1 AND 10 THEN
    RAISE EXCEPTION 'Isi 1 sampai 10 rekening tujuan.';
  END IF;
  FOR v_x IN SELECT * FROM jsonb_array_elements(p -> 'rekening') LOOP
    IF length(btrim(COALESCE(v_x ->> 'bank', ''))) NOT BETWEEN 1 AND 60
    OR length(btrim(COALESCE(v_x ->> 'nama_rekening', ''))) NOT BETWEEN 1 AND 100 THEN
      RAISE EXCEPTION 'Bank dan nama pemilik rekening wajib diisi.';
    END IF;
    IF COALESCE(v_x ->> 'no_rekening', '') !~ '^[0-9]{5,25}$' THEN
      RAISE EXCEPTION 'Nomor rekening harus 5 sampai 25 angka.';
    END IF;
    IF COALESCE(v_x ->> 'nominal', '') !~ '^[1-9][0-9]{0,12}$' THEN
      RAISE EXCEPTION 'Nominal tiap rekening harus angka bulat lebih dari 0.';
    END IF;
    v_dibagi   := v_dibagi + (v_x ->> 'nominal')::BIGINT;
    v_rekening := v_rekening || jsonb_build_array(jsonb_build_object(
      'bank', btrim(v_x ->> 'bank'), 'no_rekening', v_x ->> 'no_rekening',
      'nama_rekening', btrim(v_x ->> 'nama_rekening'), 'nominal', (v_x ->> 'nominal')::BIGINT));
  END LOOP;
  IF v_dibagi <> v_total THEN
    RAISE EXCEPTION 'Jumlah transfer ke rekening harus sama dengan total pengajuan.';
  END IF;

  v_bukti := public.periksa_bukti_reimburse(p -> 'bukti', v_uid, true);

  SELECT v_awalan || lpad((COALESCE(MAX(substr(nomor, length(v_awalan) + 1)::INT), 0) + 1)::TEXT, 4, '0')
    INTO v_nomor FROM reimburse WHERE nomor LIKE v_awalan || '%';

  INSERT INTO reimburse (nomor, id_kirim, karyawan_id, nama_pemohon, email_pemohon, divisi_pemohon, kategori,
                         tanggal, keperluan, rincian, total, rekening, bukti)
  VALUES (v_nomor, v_id_kirim, v_uid, v_nama, v_email, v_divisi, p ->> 'kategori',
          v_tanggal, btrim(p ->> 'keperluan'), v_rincian, v_total,
          v_rekening, v_bukti)
  RETURNING id INTO v_id;

  INSERT INTO reimburse_riwayat (reimburse_id, aktor_id, aktor_nama, aksi)
  VALUES (v_id, v_uid, v_nama, 'diajukan');
  RETURN v_nomor;
END;
$$;

-- 5. Memutuskan. Bentuk lama (3 isian) dibuang dulu, supaya panggilannya tidak rancu.
DROP FUNCTION IF EXISTS public.putuskan_reimburse (UUID, TEXT, TEXT);
CREATE OR REPLACE FUNCTION public.putuskan_reimburse (p_id UUID, p_aksi TEXT, p_catatan TEXT DEFAULT NULL, p_bukti JSONB DEFAULT NULL)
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
  v_bukti   JSONB;     -- bukti transfer dari Finance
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
      RAISE EXCEPTION 'Pengajuan milik sendiri harus diputuskan petugas lain.' USING ERRCODE = 'insufficient_privilege';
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

  IF p_aksi = 'bayar' THEN
    v_bukti := public.periksa_bukti_reimburse(p_bukti, v_uid, false);
  END IF;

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
  INSERT INTO reimburse_riwayat (reimburse_id, aktor_id, aktor_nama, aksi, catatan, lampiran)
  VALUES (p_id, v_uid, v_nama,
          CASE WHEN p_aksi = 'batal_bayar'       THEN 'pembayaran dibatalkan'
               WHEN v_bod AND p_aksi = 'setuju'  THEN 'disetujui BoD'
               WHEN v_bod AND p_aksi = 'tolak'   THEN 'ditolak BoD'
               WHEN p_aksi = 'setuju'            THEN 'disetujui'
               ELSE v_baru END, v_catatan, v_bukti);
  RETURN v_baru;
END;
$$;

-- 6. Hak menjalankan
REVOKE EXECUTE ON FUNCTION public.periksa_bukti_reimburse(jsonb,uuid,boolean) FROM PUBLIC, anon, authenticated;
DO $$
DECLARE f TEXT;
BEGIN
  FOREACH f IN ARRAY ARRAY['bukti_transfer_saya(text)', 'putuskan_reimburse(uuid,text,text,jsonb)'] LOOP
    EXECUTE 'REVOKE EXECUTE ON FUNCTION public.' || f || ' FROM PUBLIC, anon';
    EXECUTE 'GRANT  EXECUTE ON FUNCTION public.' || f || ' TO authenticated';
  END LOOP;
END $$;

COMMIT;

-- Pemeriksaan: 11 baris; "anon" selalu false; "login" true kecuali periksa_bukti_reimburse.
SELECT p.proname AS fungsi,
       has_function_privilege('anon', p.oid, 'EXECUTE')          AS anon,
       has_function_privilege('authenticated', p.oid, 'EXECUTE') AS login
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
 WHERE n.nspname = 'public' AND (p.proname LIKE '%reimburse%' OR p.proname = 'bukti_transfer_saya')
 ORDER BY 1;
