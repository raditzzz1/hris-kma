-- ============================================================
-- FASE 29: pengajuan Request Payment milik Manager langsung ke BoD
-- Aman dijalankan ulang. Tidak mengubah tabel atau data yang ada.
-- Sesudah ini JANGAN jalankan ulang fase26/fase27: aturannya akan kembali ke lama.
-- ============================================================
-- Dulu: Manager mengajukan -> HR -> BoD. Sekarang: Manager mengajukan -> BoD.
-- Pengajuan karyawan lain tetap: Manager (atau HR) -> BoD.
BEGIN;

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
  v_role    TEXT;
BEGIN
  SELECT k.nama_lengkap, d.nama, k.role INTO v_nama, v_divisi, v_role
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
                         tanggal, keperluan, rincian, total, rekening, bukti, status)
  VALUES (v_nomor, v_id_kirim, v_uid, v_nama, v_email, v_divisi, p ->> 'kategori',
          v_tanggal, btrim(p ->> 'keperluan'), v_rincian, v_total,
          v_rekening, v_bukti,
          -- Pengajuan Manager melewati tahap Manager/HR, asal BoD memang wajib menyetujui.
          CASE WHEN v_role = 'manager' AND v_total >= public.batas_bod_reimburse() THEN 'menunggu_bod' ELSE 'menunggu' END)
  RETURNING id INTO v_id;

  INSERT INTO reimburse_riwayat (reimburse_id, aktor_id, aktor_nama, aksi)
  VALUES (v_id, v_uid, v_nama, 'diajukan');
  RETURN v_nomor;
END;
$$;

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
    -- Pengajuan Manager yang langsung ke BoD: masih bisa dibatalkan selama belum disetujui siapa pun.
    WHEN p_aksi = 'batal'       AND v_r.status = 'menunggu_bod'
     AND NOT EXISTS (SELECT 1 FROM reimburse_riwayat WHERE reimburse_id = p_id AND aksi = 'disetujui') THEN 'dibatalkan'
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

COMMIT;

-- Pemeriksaan: 2 baris, "anon" false, "login" true, "baru" true.
SELECT p.proname AS fungsi,
       has_function_privilege('anon', p.oid, 'EXECUTE')          AS anon,
       has_function_privilege('authenticated', p.oid, 'EXECUTE') AS login,
       p.prosrc LIKE '%Pengajuan Manager%'                        AS baru
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
 WHERE n.nspname = 'public' AND p.proname IN ('ajukan_reimburse', 'putuskan_reimburse')
 ORDER BY 1;
