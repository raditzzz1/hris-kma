-- ============================================================
-- FASE 28: gambar referensi untuk Request Konten (tiket.html)
-- Aman dijalankan ulang. Tidak mengubah tabel atau data yang ada.
-- ============================================================
-- Bucket PUBLIK dengan sengaja: PIC membuka gambar dari email dan Google Sheets
-- tanpa login HRIS. Nama berkasnya acak dan tidak ada policy SELECT, jadi isi
-- bucket tidak bisa didaftar; hanya yang punya link yang bisa membuka.
-- Jangan dipakai untuk dokumen pribadi atau gaji.
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('referensi-konten', 'referensi-konten', true, 5242880, ARRAY['image/jpeg'])
ON CONFLICT (id) DO UPDATE
  SET public = true,
      file_size_limit = EXCLUDED.file_size_limit,
      allowed_mime_types = EXCLUDED.allowed_mime_types;

-- Hanya karyawan aktif, dan hanya ke foldernya sendiri. Tanpa policy UPDATE dan
-- DELETE: gambar yang sudah masuk tiket tidak bisa ditukar atau dihilangkan.
DROP POLICY IF EXISTS "referensi_konten_unggah" ON storage.objects;
CREATE POLICY "referensi_konten_unggah" ON storage.objects
  FOR INSERT TO authenticated WITH CHECK (
    bucket_id = 'referensi-konten'
    AND (storage.foldername(name))[1] = auth.uid()::text
    AND EXISTS (SELECT 1 FROM public.karyawan k
                 WHERE k.id = auth.uid() AND k.status = 'aktif'));

-- Cek: harus muncul 1 baris bucket (public = true) dan 1 policy.
SELECT b.id, b.public, b.file_size_limit, p.policyname, p.cmd
  FROM storage.buckets b
  LEFT JOIN pg_policies p ON p.schemaname = 'storage' AND p.policyname LIKE 'referensi_konten%'
 WHERE b.id = 'referensi-konten';
