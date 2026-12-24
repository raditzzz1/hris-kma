// reimburse-email.gs — email pemberitahuan saat ada pengajuan reimburse baru
//
// Dipanggil halaman reimburse.html sesudah pengajuan tersimpan. Halaman hanya
// mengirim token login dan ID pengajuan; ISI email selalu dibaca script ini
// dari database memakai token itu, jadi tidak bisa dikarang dari browser.
//
// Berkas ini ikut tayang bersama HRIS, jadi JANGAN menaruh alamat email di
// sini. Alamat disimpan di Project Settings > Script Properties:
//   EMAIL_MANAGER, EMAIL_BOD, EMAIL_HR, EMAIL_FINANCE   (pisahkan dengan koma)
//   URL_HRIS   alamat HRIS, untuk tombol di email
//   MODE_UJI   "tidak" = kirim sungguhan. Selain itu (termasuk kosong) semua
//              email masuk ke pemilik script saja.
//
// Nomor rekening dan bukti SENGAJA tidak ikut di email: keduanya hanya bisa
// dilihat di HRIS oleh pemohon, Manager, Finance, dan HR.

const SUPABASE_URL = 'https://lguhgtzqcacqjkckcbth.supabase.co';
// Kunci "anon" memang untuk publik (sama dengan yang ada di halaman HRIS).
const SUPABASE_ANON_KEY = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImxndWhndHpxY2FjcWprY2tjYnRoIiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODIzNTIxNTIsImV4cCI6MjA5NzkyODE1Mn0.hJI-gtGnZvKdIeApSrszdXR9zJI70con4jUVfbuNDHk';

const PERAN = ['EMAIL_MANAGER', 'EMAIL_BOD', 'EMAIL_HR', 'EMAIL_FINANCE'];
const KATEGORI = { transport: 'Transport dan perjalanan', operasional: 'Operasional kantor', kesehatan: 'Kesehatan', lainnya: 'Lain-lain' };
const HARI_BERLAKU = 7;   // pengajuan yang lebih lama tidak dikabarkan lagi
const POLA_ID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;

function doGet() {
  return ContentService.createTextOutput('Reimburse dibuka lewat HRIS.');
}

function doPost(e) {
  let hasil;
  try {
    const kiriman = JSON.parse(e.postData.contents);
    hasil = { ok: true, terkirim: kabari_(kiriman.token, kiriman.id) };
  } catch (err) {
    console.error(err.stack || err.message);
    hasil = { ok: false };
  }
  return ContentService.createTextOutput(JSON.stringify(hasil)).setMimeType(ContentService.MimeType.JSON);
}

// Mengembalikan ID yang sudah dikabarkan (sekarang atau sebelumnya).
function kabari_(token, id) {
  if (typeof token !== 'string' || !/^[\w-]+\.[\w-]+\.[\w-]+$/.test(token)) throw new Error('Token tidak sah');
  const daftar = (Array.isArray(id) ? id : []).filter(function (x) { return POLA_ID.test(x); }).slice(0, 20);
  if (!daftar.length) return [];

  const user = ambil_('/auth/v1/user', token);
  if (!user || !user.id) throw new Error('Login tidak berlaku');
  const batas = new Date(Date.now() - HARI_BERLAKU * 86400000).toISOString();
  // Hanya pengajuan milik pemanggil sendiri, yang masih menunggu.
  const baris = ambil_('/rest/v1/reimburse?select=id,nomor,nama_pemohon,divisi_pemohon,kategori,tanggal,keperluan,rincian,total' +
    '&karyawan_id=eq.' + user.id + '&status=eq.menunggu&created_at=gte.' + batas + '&id=in.(' + daftar.join(',') + ')', token) || [];

  const props = PropertiesService.getScriptProperties();
  const lock = LockService.getScriptLock();
  lock.waitLock(20000);
  try {
    const atur = props.getProperties();
    bersihkan_(props, atur);
    return baris.filter(function (r) {
      const kunci = 'KIRIM_' + r.id;
      if (atur[kunci]) return true;            // sudah pernah: jangan kirim dua kali
      try {
        kirim_(r, atur);
        props.setProperty(kunci, String(Date.now()));
        return true;
      } catch (err) {
        console.error(r.nomor + ': ' + err.message);   // dicoba lagi saat pemohon membuka halamannya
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

// Penanda dibuang sesudah lewat masa berlaku, supaya simpanan tidak menumpuk.
function bersihkan_(props, atur) {
  Object.keys(atur).forEach(function (k) {
    if (k.indexOf('KIRIM_') === 0 && Date.now() - Number(atur[k]) > (HARI_BERLAKU + 2) * 86400000) props.deleteProperty(k);
  });
}

function penerima_(atur) {
  const hasil = [];
  PERAN.forEach(function (p) {
    String(atur[p] || '').split(',').forEach(function (x) {
      const s = x.trim().toLowerCase();
      if (/^[^\s@,;<>"']+@[^\s@,;<>"']+\.[^\s@,;<>"']{2,}$/.test(s) && hasil.indexOf(s) < 0) hasil.push(s);
    });
  });
  return hasil;
}

function kirim_(r, atur) {
  const tujuan = penerima_(atur);
  if (!tujuan.length) throw new Error('Belum ada alamat penerima di Script Properties');
  const uji = atur.MODE_UJI !== 'tidak';
  const ke = uji ? [Session.getEffectiveUser().getEmail()] : tujuan;
  if (MailApp.getRemainingDailyQuota() < ke.length) throw new Error('Kuota email harian habis');

  const baris = [
    ['Nomor', r.nomor],
    ['Pemohon', r.nama_pemohon + (r.divisi_pemohon ? ' (' + r.divisi_pemohon + ')' : '')],
    ['Kategori', KATEGORI[r.kategori] || r.kategori],
    ['Tanggal pengeluaran', String(r.tanggal).split('-').reverse().join('/')],
    ['Keperluan', r.keperluan],
    ['Rincian', r.rincian.map(function (x) { return x.deskripsi + ': ' + rupiah_(x.nominal); }).join('\n')],
    ['Total', rupiah_(r.total)]
  ];
  const url = /^https:\/\//.test(atur.URL_HRIS || '') ? atur.URL_HRIS.replace(/\/+$/, '') + '/reimburse.html' : '';
  const pembuka = 'Ada pengajuan reimburse baru yang menunggu keputusan Manager atau HR.';
  const catatan = 'Bukti dan nomor rekening bisa dilihat Manager, Finance, dan HR di HRIS. Finance mentransfer setelah pengajuan disetujui.';
  const ujian = uji ? 'Mode uji. Aslinya untuk: ' + tujuan.join(', ') : '';

  MailApp.sendEmail({
    to: ke.join(','),
    name: 'HRIS KMA',
    subject: ((uji ? '[UJI] ' : '') + '[' + r.nomor + '] Reimburse baru: ' + r.nama_pemohon + ', ' + rupiah_(r.total)).replace(/\s+/g, ' ').slice(0, 200),
    body: (ujian ? ujian + '\n\n' : '') + pembuka + '\n\n' +
      baris.map(function (b) { return b[0] + ': ' + b[1]; }).join('\n') + '\n\n' + (url ? 'Buka di HRIS: ' + url + '\n\n' : '') + catatan,
    htmlBody: '<div style="font:15px/1.6 Arial,sans-serif;color:#0f172a;max-width:560px">' +
      (ujian ? '<p style="color:#92400e">' + esc_(ujian) + '</p>' : '') + '<p>' + pembuka + '</p><table style="border-collapse:collapse">' +
      baris.map(function (b) {
        return '<tr><td style="padding:5px 16px 5px 0;color:#64748b;vertical-align:top">' + b[0] + '</td><td style="padding:5px 0">' +
          esc_(b[1]).replace(/\n/g, '<br>') + '</td></tr>';
      }).join('') + '</table>' +
      (url ? '<p style="margin:20px 0"><a href="' + esc_(url) + '" style="background:#004499;color:#fff;padding:11px 20px;border-radius:8px;text-decoration:none">Buka di HRIS</a></p>' : '') +
      '<p style="color:#64748b;font-size:13px">' + catatan + '</p></div>'
  });
}

function rupiah_(n) { return 'Rp ' + String(n).replace(/\B(?=(\d{3})+(?!\d))/g, '.'); }
function esc_(s) {
  return String(s == null ? '' : s).replace(/[&<>"']/g, function (c) {
    return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
  });
}

// Jalankan sekali dari editor: memberi izin email dan memeriksa setelan.
function periksaSetelan() {
  const atur = PropertiesService.getScriptProperties().getProperties();
  PERAN.concat('URL_HRIS').forEach(function (k) { console.log(k + ': ' + (atur[k] || '(KOSONG)')); });
  console.log('Mode: ' + (atur.MODE_UJI === 'tidak' ? 'SUNGGUHAN' : 'uji, email hanya ke ' + Session.getEffectiveUser().getEmail()));
  console.log('Sisa kuota email hari ini: ' + MailApp.getRemainingDailyQuota() + ', penerima per pengajuan: ' + penerima_(atur).length);
  UrlFetchApp.fetch(SUPABASE_URL + '/auth/v1/health', { headers: { apikey: SUPABASE_ANON_KEY }, muteHttpExceptions: true });
}
