-- ============================================================
-- FASE 31 — Dashboard BoD: statistik perusahaan & Perlu Perhatian
-- ============================================================
-- Dijalankan: 29 Desember 2026
--
-- MASALAHNYA
-- Tidak ada satu pun aturan RLS yang menyebut peran 'bod'. Akibatnya BoD hanya
-- bisa membaca barisnya sendiri: 1 karyawan, 0 absensi, 0 cuti, 0 sertifikat.
-- Kalau kartu statistik sekadar ditampilkan, BoD akan melihat
-- "Total Karyawan: 1, Belum Absen: 1" — angka palsu, lebih buruk daripada
-- tidak ada kartu sama sekali.
--
-- KEPUTUSAN PENGGUNA (29 Des 2026)
-- Ditawarkan dua jalan: (a) memberi BoD akses baca penuh ke tabel karyawan,
-- atau (b) satu fungsi khusus yang hanya mengembalikan seperlunya.
-- Pengguna memilih (b). Alasannya: akses baca penuh akan membuka GAJI,
-- NIK KTP, NPWP, alamat, dan kontak darurat 35 karyawan kepada kedua
-- direktur — jauh melebihi yang diminta.
--
-- Karena itu fungsi di bawah TIDAK mengembalikan gaji_pokok, nik_ktp, npwp,
-- alamat, no_hp, maupun kontak darurat. Hanya nama, tanggal lahir, dan
-- tanggal berakhir kontrak — persis yang ditampilkan kartu Perlu Perhatian.
--
-- KENAPA MENGEMBALIKAN DATA MENTAH, BUKAN ANGKA JADI
-- Sempat dipertimbangkan menghitung "hadir/izin/belum" langsung di SQL.
-- Tidak jadi: aturannya sudah ada di JavaScript dan dipakai HR. Menyalinnya
-- ke SQL berarti dua sumber aturan yang pasti akan berbeda suatu hari —
-- persis masalah yang dulu terjadi antara Dashboard dan Absensi. Jadi fungsi
-- ini hanya mengambilkan bahannya; yang menghitung tetap kode yang sama.
--
-- TANGGAL DIKIRIM DARI HALAMAN, bukan CURRENT_DATE. Server Supabase memakai
-- UTC, sedangkan karyawan di WIB. Lewat tengah malam WIB, CURRENT_DATE di
-- server masih tanggal kemarin dan angkanya akan meleset.
-- ============================================================


-- ------------------------------------------------------------
-- 1) is_bod() — mengikuti pola is_hr_admin()
-- ------------------------------------------------------------
-- Ikut memeriksa status = 'aktif'. Ini pelajaran fase22: tanpa itu, direktur
-- yang sudah tidak menjabat tetap memegang aksesnya.
CREATE OR REPLACE FUNCTION public.is_bod ()
RETURNS BOOLEAN
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1 FROM karyawan
     WHERE id = auth.uid() AND role = 'bod' AND status = 'aktif'
  );
$$;

-- JANGAN cabut EXECUTE dari fungsi semacam ini kalau nanti dipakai di dalam
-- policy RLS — fungsi di dalam policy berjalan sebagai pengguna yang mengakses.
REVOKE EXECUTE ON FUNCTION public.is_bod() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.is_bod() FROM anon;
GRANT  EXECUTE ON FUNCTION public.is_bod() TO authenticated;


-- ------------------------------------------------------------
-- 2) data_dashboard_bod(tanggal)
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.data_dashboard_bod (p_tanggal DATE)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public, pg_temp
AS $$
DECLARE hasil JSONB;
BEGIN
  -- Pelajaran fase25: fungsi SECURITY DEFINER WAJIB memeriksa pemanggilnya.
  -- Tanpa ini, siapa pun yang punya kunci anon publik bisa memanggilnya.
  IF NOT (public.is_bod() OR public.is_hr_admin()) THEN
    RAISE EXCEPTION 'Hanya BoD atau HR Admin yang boleh membuka ringkasan ini.'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF p_tanggal IS NULL THEN
    RAISE EXCEPTION 'Tanggal wajib diisi.' USING ERRCODE = 'check_violation';
  END IF;

  SELECT jsonb_build_object(

    -- Karyawan aktif. Hanya 5 kolom: tidak ada gaji, NIK KTP, NPWP, alamat,
    -- no_hp, maupun kontak darurat.
    --
    -- 'role' ikut dikirim, dan itu PENTING. Dashboard HR menyaring dua hal
    -- secara BERBEDA, dan BoD harus mengikuti persis supaya angkanya tidak
    -- berselisih dengan yang dilihat HR:
    --   - kartu statistik  : role <> 'bod'  (direktur tidak absen lewat HRIS,
    --     kalau ikut dihitung mereka selamanya masuk "Belum Absen")
    --   - Perlu Perhatian  : semua yang aktif, direktur termasuk (kontrak dan
    --     ulang tahunnya tetap perlu terpantau)
    -- Penyaringan itu dikerjakan di JavaScript, bukan di sini, supaya
    -- aturannya tetap satu sumber dengan milik HR.
    'aktif', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
               'id', k.id,
               'nama_lengkap', k.nama_lengkap,
               'role', k.role,
               'tanggal_lahir', k.tanggal_lahir,
               'tanggal_berakhir_kontrak', k.tanggal_berakhir_kontrak))
        FROM karyawan k WHERE k.status = 'aktif'), '[]'::jsonb),

    -- Absensi pada tanggal itu. Sengaja TIDAK disaring "hanya yang aktif",
    -- supaya hitungannya sama persis dengan yang dilihat HR.
    'absensi', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('karyawan_id', a.karyawan_id, 'status', a.status))
        FROM absensi a WHERE a.tanggal = p_tanggal), '[]'::jsonb),

    -- Siapa yang sedang cuti/izin disetujui pada tanggal itu. Cukup daftar id:
    -- cuti yang disetujui tidak pernah membuat baris absensi, jadi tanpa ini
    -- mereka salah terhitung sebagai "Belum Absen".
    'cuti', COALESCE((
      SELECT jsonb_agg(DISTINCT p.karyawan_id)
        FROM pengajuan_cuti p
       WHERE p.status = 'disetujui'
         AND p.tanggal_mulai   <= p_tanggal
         AND p.tanggal_selesai >= p_tanggal), '[]'::jsonb),

    -- Sertifikat yang (akan) kedaluwarsa dalam 60 hari.
    'sertifikasi', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
               'nama_sertifikat', s.nama_sertifikat,
               'tanggal_expired', s.tanggal_expired,
               'nama_karyawan',   k.nama_lengkap)
               ORDER BY s.tanggal_expired)
        FROM sertifikasi s LEFT JOIN karyawan k ON k.id = s.karyawan_id
       WHERE s.tanggal_expired IS NOT NULL
         AND s.tanggal_expired <= p_tanggal + 60), '[]'::jsonb)

  ) INTO hasil;

  RETURN hasil;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.data_dashboard_bod(DATE) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.data_dashboard_bod(DATE) FROM anon;
GRANT  EXECUTE ON FUNCTION public.data_dashboard_bod(DATE) TO authenticated;


-- ============================================================
-- YANG SENGAJA TIDAK DILAKUKAN
-- ============================================================
-- Tidak ada policy RLS baru. Tabel karyawan, absensi, pengajuan_cuti, dan
-- sertifikasi tetap tertutup bagi BoD. Satu-satunya jalan masuk adalah fungsi
-- di atas, yang isinya sudah dibatasi.
--
-- Akibat sampingan yang perlu disadari: halaman Data Karyawan bagi BoD tetap
-- hanya menampilkan dirinya sendiri, sama seperti sebelumnya. Itu memang
-- keadaan yang sudah berjalan, bukan sesuatu yang berubah karena berkas ini.
--
-- JEBAKAN SAAT MENGUJI: is_bod() dan is_hr_admin() SELALU mengembalikan false
-- di SQL Editor Supabase, karena auth.uid() kosong di sana. Jadi memanggil
-- data_dashboard_bod() langsung dari SQL Editor SEHARUSNYA gagal. Itu tanda
-- pengamannya bekerja, bukan tanda ada yang rusak.
