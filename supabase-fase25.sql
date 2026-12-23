-- ============================================================
-- FASE 25 — TUTUP CELAH tambah_terpakai_cuti
-- Jalankan di Supabase: SQL Editor > New Query
-- ============================================================
-- Ditemukan 23 Desember 2026 lewat pemindai keamanan Supabase.
--
-- MASALAHNYA
--
--   Fungsi public.tambah_terpakai_cuti() dipakai halaman Cuti saat HR
--   menyetujui pengajuan (cuti.html, fungsi confirmAction). Keadaannya:
--
--     - SECURITY DEFINER  -> menembus RLS, berjalan sebagai pemilik tabel
--     - TIDAK ada pemeriksaan siapa pemanggilnya, sama sekali
--     - hak EXECUTE dimiliki `anon` DAN `authenticated`
--     - p_jumlah tidak dibatasi, boleh NEGATIF
--
--   Kunci anon ada di dalam kode halaman (memang begitu rancangan Supabase),
--   jadi praktis siapa pun bisa memanggil
--   POST /rest/v1/rpc/tambah_terpakai_cuti dan mengubah jatah cuti terpakai
--   MILIK SIAPA PUN: mengenolkan cuti sendiri yang sudah diambil (p_jumlah
--   negatif), atau menghabiskan jatah cuti rekan kerja.
--
--   Keluarga yang sama dengan celah karyawan_update_own yang ditutup di
--   fase17. Fungsi ini juga tak pernah ada di berkas .sql mana pun — dibuat
--   langsung lewat SQL Editor dan tak tercatat. Berkas ini sekalian
--   mencatatkannya.
--
-- Aman dijalankan berulang. Tidak mengubah data, hanya definisi & hak akses.
-- ============================================================


-- ============================================================
-- 1. tambah_terpakai_cuti — beri penjagaan
-- ============================================================
-- Badannya tetap sama persis (UPDATE saldo_cuti SET terpakai = terpakai + n).
-- Yang ditambahkan cuma pagar di sekelilingnya.
--
-- Kenapa tetap SECURITY DEFINER: fungsi ini sengaja menembus RLS supaya HR
-- bisa menambah `terpakai` milik karyawan lain. Yang salah bukan SECURITY
-- DEFINER-nya, tapi tidak adanya pemeriksaan.
CREATE OR REPLACE FUNCTION public.tambah_terpakai_cuti (
  p_karyawan_id   UUID,
  p_jenis_cuti_id UUID,
  p_tahun         INTEGER,
  p_jumlah        INTEGER
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp      -- lihat catatan di bagian 3
AS $$
BEGIN
  -- Hanya HR Admin yang aktif. is_hr_admin() sudah ikut memeriksa status
  -- sejak fase22, jadi HR yang dinonaktifkan pun tertolak di sini.
  IF NOT public.is_hr_admin() THEN
    RAISE EXCEPTION 'Hanya HR Admin yang boleh mengubah cuti terpakai.'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  -- Angka negatif akan MENGURANGI cuti terpakai, yaitu mengembalikan jatah
  -- cuti yang sudah diambil. Fungsi ini hanya dipakai saat MENYETUJUI cuti,
  -- jadi nilainya selalu positif. Pembatalan cuti ditangani di tempat lain.
  IF p_jumlah IS NULL OR p_jumlah <= 0 THEN
    RAISE EXCEPTION 'Jumlah hari harus lebih dari 0 (diterima: %).', p_jumlah
      USING ERRCODE = 'check_violation';
  END IF;

  UPDATE saldo_cuti
     SET terpakai = COALESCE(terpakai, 0) + p_jumlah
   WHERE karyawan_id   = p_karyawan_id
     AND jenis_cuti_id = p_jenis_cuti_id
     AND tahun         = p_tahun;

  -- Sengaja TIDAK melempar error kalau tak ada baris yang cocok. Saat ini
  -- banyak karyawan belum punya baris saldo_cuti, dan menggagalkan
  -- persetujuan cuti mereka jauh lebih merugikan daripada potongan yang
  -- tidak tercatat. Sifat ini sudah berlaku sejak sebelum berkas ini dan
  -- sengaja dibiarkan apa adanya di sini.
END;
$$;

-- Cabut dari semua orang, lalu berikan hanya kepada pengguna yang sudah
-- login. Penjagaan is_hr_admin() di atas yang menyaring lebih lanjut; ini
-- lapisan kedua supaya yang belum login tak bisa menyentuhnya sama sekali.
REVOKE EXECUTE ON FUNCTION public.tambah_terpakai_cuti(UUID, UUID, INTEGER, INTEGER) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.tambah_terpakai_cuti(UUID, UUID, INTEGER, INTEGER) FROM anon;
GRANT  EXECUTE ON FUNCTION public.tambah_terpakai_cuti(UUID, UUID, INTEGER, INTEGER) TO authenticated;


-- ============================================================
-- 2. statistik_foto_profil — jangan layani yang belum login
-- ============================================================
-- Isinya cuma dua angka (jumlah karyawan aktif & berapa yang sudah pasang
-- foto), bukan data pribadi. Tapi dipanggilnya dari dashboard, yaitu selalu
-- dalam keadaan sudah login -- tak ada alasan `anon` boleh tahu jumlah
-- karyawan perusahaan.
REVOKE EXECUTE ON FUNCTION public.statistik_foto_profil() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.statistik_foto_profil() FROM anon;
GRANT  EXECUTE ON FUNCTION public.statistik_foto_profil() TO authenticated;


-- ============================================================
-- 3. Dua fungsi tanpa search_path — perapian, bukan celah
-- ============================================================
-- Pemindai Supabase menandai keduanya. Perlu jujur soal bobotnya: KEDUANYA
-- `SECURITY INVOKER` (berjalan sebagai pemanggilnya sendiri), jadi tidak
-- pernah bisa dipakai menaikkan hak akses. _log_kolom_diabaikan bahkan tidak
-- menyentuh tabel apa pun. Diberi search_path supaya daftar peringatan
-- bersih dan kebiasaannya seragam -- bukan karena ada yang bocor.
--
-- Badan kedua fungsi disalin apa adanya dari yang sedang berjalan.
CREATE OR REPLACE FUNCTION public.update_updated_at ()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  NEW.updated_at = NOW();
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public._log_kolom_diabaikan (t TEXT, k TEXT)
RETURNS BOOLEAN
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT k IN ('updated_at', 'created_at', 'foto_url')
$$;


-- ============================================================
-- 4. YANG SENGAJA TIDAK DISENTUH
-- ============================================================
-- Pemindai juga menandai catat_aktivitas(), cegah_ubah_kolom_sensitif(),
-- handle_new_user() dan saldo_cuti_karyawan_baru() karena anon/authenticated
-- punya hak EXECUTE atasnya. KEEMPATNYA fungsi trigger (RETURNS trigger):
-- Postgres menolak memanggilnya lewat RPC, jadi tak bisa dieksploitasi.
--
-- Hak EXECUTE-nya dibiarkan DENGAN SENGAJA. Pemeriksaan hak untuk fungsi
-- trigger dilakukan saat CREATE TRIGGER, bukan saat trigger berjalan, jadi
-- mencabutnya seharusnya aman -- tapi "seharusnya" tidak cukup untuk empat
-- trigger yang menempel di absensi, karyawan dan log aktivitas. Pernah ada
-- kejadian absensi gagal total gara-gara mengutak-atik fungsi trigger.
-- Risikonya nol, taruhannya tidak. Jadi dibiarkan.
--
-- is_hr_admin() dan is_manager() juga ditandai. Keduanya tak berbahaya: yang
-- dijawab cuma "apakah SAYA HR / manager" tentang pemanggilnya sendiri, dan
-- bagi anon jawabannya selalu false. (Peran 'manager' sendiri sudah dihapus
-- dari sistem; fungsinya tinggal menganggur.)
--
-- JANGAN PERNAH mencabut EXECUTE dari is_hr_admin(). Puluhan policy RLS
-- memanggilnya, dan fungsi di dalam policy dijalankan SEBAGAI pengguna yang
-- sedang mengakses -- haknya ikut diperiksa saat itu juga. Mencabutnya akan
-- membuat setiap policy yang memakainya gagal, yaitu mematikan hampir
-- seluruh akses data aplikasi. Peringatan pemindai untuk fungsi ini memang
-- harus dibiarkan menyala.
--
-- Perlindungan kata sandi bocor (HaveIBeenPwned) TIDAK bisa dinyalakan lewat
-- SQL. Itu saklar di Dashboard: Authentication > Policies > Password security.


-- ============================================================
-- 5. CARA MEMERIKSA
-- ============================================================

-- 5a. Hak akses & setelan fungsi. Yang diharapkan:
--     tambah_terpakai_cuti  -> anon=tidak, authenticated=BISA, search_path diset
--     statistik_foto_profil -> anon=tidak, authenticated=BISA
SELECT p.proname,
       p.prosecdef AS security_definer,
       COALESCE(array_to_string(p.proconfig, ', '), '(TIDAK diset)') AS konfigurasi,
       CASE WHEN has_function_privilege('anon',          p.oid, 'EXECUTE') THEN 'BISA' ELSE 'tidak' END AS anon,
       CASE WHEN has_function_privilege('authenticated', p.oid, 'EXECUTE') THEN 'BISA' ELSE 'tidak' END AS authenticated
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
 WHERE n.nspname = 'public'
   AND p.proname IN ('tambah_terpakai_cuti','statistik_foto_profil','update_updated_at','_log_kolom_diabaikan')
 ORDER BY p.proname;

-- 5b. JEBAKAN saat menguji di SQL Editor:
--     is_hr_admin() SELALU false di sini, karena auth.uid() kosong -- tidak
--     ada pengguna yang login di SQL Editor. Jadi perintah di bawah ini
--     HARUS gagal dengan "Hanya HR Admin yang boleh mengubah cuti terpakai."
--     Kegagalan itu TANDA BERHASIL, bukan tanda rusak. Hilangkan komentarnya
--     kalau mau membuktikan sendiri:
--
-- SELECT public.tambah_terpakai_cuti(
--   (SELECT id FROM karyawan LIMIT 1),
--   (SELECT id FROM jenis_cuti WHERE kode='tahunan'),
--   2026, 1);
