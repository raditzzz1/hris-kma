// reimburse-drive.gs — salinan bukti Request Payment ke Google Drive
//
// Dipasang di akun Google pemilik Drive tujuan (bukan akun pengirim email).
// Berkas asli tetap di Supabase; yang di sini hanya salinan untuk pembukuan.
// Dipanggil halaman reimburse.html: halaman hanya mengirim token login dan ID
// pengajuan, daftar berkasnya dibaca script ini sendiri dari database.
//
// SUSUNAN   Request Payment / 2026-12 / RMB-2026-0001 - Nama pemohon / Invoice - nota.jpg
//
// Folder dan berkas dikenali dari penanda tersembunyi (appProperties), bukan
// dari nama, jadi boleh diganti nama atau dipindah di Drive.
//
// Izin Drive-nya "drive.file": script hanya bisa melihat berkas buatannya
// sendiri, bukan isi Drive lainnya. Ini diatur di appsscript.json
// (salinannya: reimburse-drive.appsscript.json). Jangan memakai DriveApp,
// karena itu meminta izin ke seluruh Drive.

const SUPABASE_URL = 'https://lguhgtzqcacqjkckcbth.supabase.co';
// Kunci "anon" memang untuk publik (sama dengan yang ada di halaman HRIS).
const SUPABASE_ANON_KEY = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImxndWhndHpxY2FjcWprY2tjYnRoIiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODIzNTIxNTIsImV4cCI6MjA5NzkyODE1Mn0.hJI-gtGnZvKdIeApSrszdXR9zJI70con4jUVfbuNDHk';

const POLA_ID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;
const JENIS_FOLDER = 'application/vnd.google-apps.folder';
const BATAS_MS = 4 * 60000;   // Apps Script dihentikan Google sesudah 6 menit

function doGet() {
  return ContentService.createTextOutput('Salinan bukti dibuat lewat HRIS.');
}

function doPost(e) {
  let hasil;
  try {
    const kiriman = JSON.parse(e.postData.contents);
    hasil = { ok: true, terkirim: salin_(kiriman.token, kiriman.id) };
  } catch (err) {
    console.error(err.stack || err.message);
    hasil = { ok: false };
  }
  return ContentService.createTextOutput(JSON.stringify(hasil)).setMimeType(ContentService.MimeType.JSON);
}

// Mengembalikan ID pengajuan yang SEMUA berkasnya sudah ada di Drive.
function salin_(token, id) {
  if (typeof token !== 'string' || !/^[\w-]+\.[\w-]+\.[\w-]+$/.test(token)) throw new Error('Token tidak sah');
  const daftar = (Array.isArray(id) ? id : []).filter(function (x) { return POLA_ID.test(x); }).slice(0, 20);
  if (!daftar.length) return [];

  const user = ambil_('/auth/v1/user', token);
  if (!user || !user.id) throw new Error('Login tidak berlaku');
  // Token pemanggil dipakai, jadi yang terbaca hanya yang memang boleh ia lihat (RLS).
  const baris = ambil_('/rest/v1/reimburse?select=id,nomor,nama_pemohon,created_at,bukti,riwayat:reimburse_riwayat(lampiran)' +
    '&id=in.(' + daftar.join(',') + ')', token) || [];

  const mulai = Date.now();
  const lock = LockService.getScriptLock();   // dua orang bersamaan tidak membuat salinan kembar
  lock.waitLock(20000);
  try {
    return baris.filter(function (r) {
      try {
        const berkas = r.bukti.map(function (b) { return { path: b.path, nama: (b.jenis ? b.jenis + ' - ' : '') + b.nama }; });
        r.riwayat.forEach(function (h) {
          (h.lampiran || []).forEach(function (b) { berkas.push({ path: b.path, nama: 'Bukti transfer - ' + b.nama }); });
        });
        let folder = null;
        berkas.forEach(function (b) {
          if (cari_('berkas', kode_(b.path))) return;
          if (Date.now() - mulai > BATAS_MS) throw new Error('waktu habis, dilanjutkan nanti');
          folder = folder || folderPengajuan_(r);
          simpan_(folder, b, token);
        });
        return true;
      } catch (err) {
        console.error(r.nomor + ': ' + err.message);   // dicoba lagi saat halaman Request Payment dibuka
        return false;
      }
    }).map(function (r) { return r.id; });
  } finally {
    lock.releaseLock();
  }
}

function ambil_(jalur, token) {
  const r = UrlFetchApp.fetch(SUPABASE_URL + jalur, {
    headers: { apikey: SUPABASE_ANON_KEY, Authorization: 'Bearer ' + token }, muteHttpExceptions: true
  });
  if (r.getResponseCode() !== 200) throw new Error('Supabase menjawab ' + r.getResponseCode());
  return JSON.parse(r.getContentText());
}

function simpan_(folder, b, token) {
  const r = UrlFetchApp.fetch(SUPABASE_URL + '/storage/v1/object/authenticated/bukti-reimburse/' + b.path.split('/').map(encodeURIComponent).join('/'), {
    headers: { apikey: SUPABASE_ANON_KEY, Authorization: 'Bearer ' + token }, muteHttpExceptions: true
  });
  if (r.getResponseCode() !== 200) throw new Error('Berkas tidak terbaca (' + r.getResponseCode() + ')');
  const akhiran = b.path.split('.').pop().toLowerCase();   // foto besar diubah HRIS menjadi JPG
  const jenis = { pdf: 'application/pdf', png: 'image/png', jpg: 'image/jpeg' }[akhiran];
  if (!jenis) throw new Error('Jenis berkas tidak dikenal');
  const nama = bersih_(b.nama.replace(/\.(jpe?g|png|pdf)$/i, '')) + '.' + akhiran;
  buat_('berkas', kode_(b.path), { name: nama, mimeType: jenis, parents: [folder] }, r.getBlob().setContentType(jenis));
}

function folderPengajuan_(r) {
  const bulan = Utilities.formatDate(new Date(r.created_at), 'Asia/Jakarta', 'yyyy-MM');
  return folder_('pengajuan', r.id, r.nomor + ' - ' + bersih_(r.nama_pemohon), function () {
    return folder_('bulan', bulan, bulan, function () {
      return folder_('akar', '1', 'Request Payment', null);
    });
  });
}

function folder_(jenis, nilai, nama, induk) {
  const ada = cari_(jenis, nilai);
  if (ada) return ada;
  const data = { name: nama, mimeType: JENIS_FOLDER };
  if (induk) data.parents = [induk()];
  return buat_(jenis, nilai, data);
}

// Penanda juga diingat sebentar di cache: hasil pencarian Drive bisa terlambat.
// Yang diingat selalu dicek masih ada, supaya folder yang dibuang dibuat ulang.
function cari_(jenis, nilai) {
  const cache = CacheService.getScriptCache(), kunci = jenis + '_' + nilai, ingat = cache.get(kunci);
  if (ingat) {
    try { if (!Drive.Files.get(ingat, { fields: 'trashed' }).trashed) return ingat; } catch (err) { /* sudah dihapus */ }
    cache.remove(kunci);
  }
  const hasil = Drive.Files.list({
    q: "trashed = false and appProperties has { key='" + jenis + "' and value='" + nilai + "' }", fields: 'files(id)', pageSize: 1
  }).files || [];
  return hasil.length ? hasil[0].id : null;
}

function buat_(jenis, nilai, data, isi) {
  data.appProperties = {};
  data.appProperties[jenis] = nilai;
  const id = (isi ? Drive.Files.create(data, isi, { fields: 'id' }) : Drive.Files.create(data, null, { fields: 'id' })).id;
  CacheService.getScriptCache().put(jenis + '_' + nilai, id, 21600);
  return id;
}

// Nama berkas di Supabase berupa UUID acak: cukup untuk mengenali salinannya.
function kode_(path) {
  const k = String(path).split('/').pop().split('.')[0];
  if (!POLA_ID.test(k)) throw new Error('Alamat berkas tidak dikenal');
  return k;
}

function bersih_(s) {
  return String(s).replace(/[\u0000-\u001f\/\\]+/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 120) || 'Tanpa nama';
}

// Jalankan sekali dari editor: memberi izin dan membuat folder "Request Payment".
function periksaSetelan() {
  const id = folder_('akar', '1', 'Request Payment', null);
  console.log('Folder: https://drive.google.com/drive/folders/' + id);
  UrlFetchApp.fetch(SUPABASE_URL + '/auth/v1/health', { headers: { apikey: SUPABASE_ANON_KEY }, muteHttpExceptions: true });
}
