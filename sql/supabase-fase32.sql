-- ============================================================
-- FASE 32: Finance boleh menandai pengajuannya SENDIRI sudah dibayar
-- ============================================================
-- Diminta 29 Des 2026: Joko (Finance) yang mentransfer, tetapi pengajuannya
-- sendiri tertahan karena aturan "milik sendiri diputuskan petugas lain".
--
-- Yang berubah HANYA putuskan_reimburse, aksi bayar dan batal_bayar.
-- Finance tetap tidak bisa menyetujui atau menolak miliknya sendiri, dan
-- bukti transfer tetap wajib. HR tidak ikut dikecualikan.
--
-- Aman dijalankan ulang. JANGAN jalankan ulang fase26, 27, atau 29 sesudah ini:
-- ketiganya memuat putuskan_reimburse versi lama.
-- ============================================================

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
    -- Milik sendiri diputuskan petugas lain. Pengecualian: Finance boleh mencatat
    -- pembayaran pengajuannya sendiri, asal BoD (orang lain) sudah menyetujui.
    IF v_r.karyawan_id = v_uid AND NOT (p_aksi IN ('bayar', 'batal_bayar')
        AND EXISTS (SELECT 1 FROM karyawan WHERE id = v_uid AND role = 'finance')
        AND EXISTS (SELECT 1 FROM reimburse_riwayat
                     WHERE reimburse_id = p_id AND aksi = 'disetujui BoD' AND aktor_id <> v_uid)) THEN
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

REVOKE ALL ON FUNCTION public.putuskan_reimburse (UUID, TEXT, TEXT, JSONB) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.putuskan_reimburse (UUID, TEXT, TEXT, JSONB) TO authenticated;

-- Harus: anon = false, login = true, baru = true
SELECT has_function_privilege('anon', p.oid, 'EXECUTE') AS anon,
       has_function_privilege('authenticated', p.oid, 'EXECUTE') AS login,
       p.prosrc LIKE '%Finance boleh mencatat%' AS baru
  FROM pg_proc p WHERE p.proname = 'putuskan_reimburse';
