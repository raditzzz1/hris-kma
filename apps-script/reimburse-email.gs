// reimburse-email.gs — email pemberitahuan Request Payment di tiap tahap
//
// Dipanggil halaman reimburse.html sesudah pengajuan atau keputusan tersimpan.
// Halaman hanya mengirim token login dan ID pengajuan; tahap, isi, dan penerima
// ditentukan script ini dari database, jadi tidak bisa dikarang dari browser.
//
// TAHAP            PENERIMA
//   masuk          Manager, BoD, HR, Finance, Pembukuan
//   menunggu BoD   BoD (pengajuan Manager: semua seperti "masuk", karena langsung ke BoD)
//   siap transfer  Finance (berikut catatan Manager/HR dan BoD saat menyetujui)
//   dibayar        pemohon, Pembukuan
//   ditolak        pemohon
//
// Berkas ini ikut tayang bersama HRIS, jadi JANGAN menaruh alamat email di
// sini. Alamat disimpan di Project Settings > Script Properties:
//   EMAIL_MANAGER, EMAIL_BOD, EMAIL_HR, EMAIL_FINANCE (yang mentransfer),
//   EMAIL_PEMBUKUAN (yang mencatat)          pisahkan dengan koma
//   URL_HRIS   alamat HRIS, untuk tombol di email
//   MODE_UJI   "tidak" = kirim sungguhan. Selain itu (termasuk kosong) semua
//              email masuk ke pemilik script saja.
//
// Nomor rekening dan bukti SENGAJA tidak ikut di email: keduanya hanya bisa
// dilihat di HRIS oleh pemohon, Manager, BoD, Finance, dan HR.

const SUPABASE_URL = 'https://lguhgtzqcacqjkckcbth.supabase.co';
// Kunci "anon" memang untuk publik (sama dengan yang ada di halaman HRIS).
const SUPABASE_ANON_KEY = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImxndWhndHpxY2FjcWprY2tjYnRoIiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODIzNTIxNTIsImV4cCI6MjA5NzkyODE1Mn0.hJI-gtGnZvKdIeApSrszdXR9zJI70con4jUVfbuNDHk';

const PERAN = ['EMAIL_MANAGER', 'EMAIL_BOD', 'EMAIL_HR', 'EMAIL_FINANCE', 'EMAIL_PEMBUKUAN'];
const KATEGORI = { transport: 'Transport dan perjalanan', operasional: 'Operasional kantor', kesehatan: 'Kesehatan',
  kol: 'KOL', affiliate: 'Affiliate', creative: 'Creative', live: 'Live', crm: 'CRM', b2b: 'B2B', event_marketing: 'Event Marketing', lainnya: 'Lain-lain' };
const HARI_BERLAKU = 7;   // perubahan yang lebih lama tidak dikabarkan lagi
const POLA_ID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;

function doGet() {
  return ContentService.createTextOutput('Request Payment dibuka lewat HRIS.');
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
  // Token pemanggil dipakai, jadi yang terbaca hanya yang memang boleh ia lihat (RLS).
  const baris = ambil_('/rest/v1/reimburse?select=id,nomor,status,dibayar_pada,nama_pemohon,email_pemohon,divisi_pemohon,kategori,tanggal,keperluan,rincian,total,riwayat:reimburse_riwayat(id,aksi,aktor_nama,catatan)' +
    '&status=neq.dibatalkan&updated_at=gte.' + batas + '&id=in.(' + daftar.join(',') + ')', token) || [];
  if (!baris.length) return [];
  const batasBod = Number(ambil_('/rest/v1/rpc/hak_reimburse', token).batas_bod);

  const props = PropertiesService.getScriptProperties();
  const lock = LockService.getScriptLock();
  lock.waitLock(20000);
  try {
    const atur = props.getProperties();
    bersihkan_(props, atur);
    return baris.filter(function (r) {
      const kunci = 'KIRIM_' + r.id + '_' + r.status + (r.dibayar_pada ? '_' + Date.parse(r.dibayar_pada) : '');
      if (atur[kunci]) return true;            // sudah pernah: jangan kirim dua kali
      try {
        kirim_(r, atur, r.total >= batasBod);
        props.setProperty(kunci, String(Date.now()));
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

// Penanda dibuang sesudah lewat masa berlaku, supaya simpanan tidak menumpuk.
function bersihkan_(props, atur) {
  Object.keys(atur).forEach(function (k) {
    if (k.indexOf('KIRIM_') === 0 && Date.now() - Number(atur[k]) > (HARI_BERLAKU + 2) * 86400000) props.deleteProperty(k);
  });
}

// Isi & penerima menurut tahap. `wajibBod`: nominalnya mencapai batas BoD.
function tahap_(r, wajibBod) {
  // Belum ada yang menyetujui tetapi sudah menunggu BoD = pengajuan Manager sendiri.
  if (r.status === 'menunggu_bod' && r.riwayat && !r.riwayat.some(function (h) { return h.aksi === 'disetujui'; })) {
    return { ke: PERAN, judul: 'Request Payment baru, perlu persetujuan BoD', pesan: 'Pengajuan ini dibuat oleh Manager, jadi langsung menunggu persetujuan BoD tanpa lewat HR. Satu persetujuan BoD sudah cukup.' };
  }
  return {
    menunggu: { ke: PERAN, judul: 'Request Payment baru', pesan: 'Ada pengajuan pembayaran baru yang menunggu keputusan Manager atau HR.' +
      (wajibBod ? ' Setelah itu perlu persetujuan BoD.' : ' Persetujuan BoD tidak diperlukan, tetapi BoD bisa menolaknya sebelum dibayar.') },
    menunggu_bod: { ke: ['EMAIL_BOD'], judul: 'Perlu persetujuan BoD', pesan: 'Pengajuan ini sudah disetujui Manager atau HR dan menunggu persetujuan BoD. Satu persetujuan BoD sudah cukup.' },
    disetujui: { ke: ['EMAIL_FINANCE'], judul: 'Siap ditransfer', pesan: 'Pengajuan ini sudah disetujui. Silakan transfer, lalu lampirkan bukti transfer dan tandai sudah dibayar di HRIS.' },
    dibayar: { ke: ['EMAIL_PEMBUKUAN'], pemohon: true, judul: 'Sudah dibayar', pesan: 'Pengajuan ini sudah dibayar. Bukti transfernya bisa dilihat di HRIS.' },
    ditolak: { ke: [], pemohon: true, judul: 'Ditolak', pesan: 'Pengajuan ini ditolak. Alasannya bisa dibaca di HRIS.' }
  }[r.status];
}

// Catatan saat menyetujui, misalnya "nego sejuta pas": Finance perlu tahu sebelum transfer.
function catatan_(r) {
  if (r.status !== 'disetujui') return [];
  return (r.riwayat || []).filter(function (h) { return h.catatan && (h.aksi === 'disetujui' || h.aksi === 'disetujui BoD'); })
    .sort(function (a, b) { return a.id - b.id; });
}

function penerima_(atur, peran, tambahan) {
  const hasil = [];
  peran.map(function (p) { return atur[p]; }).concat(tambahan || '').forEach(function (isi) {
    String(isi || '').split(',').forEach(function (x) {
      const s = x.trim().toLowerCase();
      if (/^[^\s@,;<>"']+@[^\s@,;<>"']+\.[^\s@,;<>"']{2,}$/.test(s) && hasil.indexOf(s) < 0) hasil.push(s);
    });
  });
  return hasil;
}

function kirim_(r, atur, wajibBod) {
  const t = tahap_(r, wajibBod);
  if (!t) throw new Error('Status tidak dikenal: ' + r.status);
  const tujuan = penerima_(atur, t.ke, t.pemohon ? r.email_pemohon : '');
  if (!tujuan.length) throw new Error('Belum ada alamat penerima untuk tahap ini');
  const uji = atur.MODE_UJI !== 'tidak';
  const ke = uji ? [Session.getEffectiveUser().getEmail()] : tujuan;
  if (MailApp.getRemainingDailyQuota() < ke.length) throw new Error('Kuota email harian habis');

  const pesanan = catatan_(r);
  const baris = pesanan.map(function (h) { return ['Catatan ' + (h.aksi === 'disetujui BoD' ? 'BoD' : 'Manager/HR'), h.catatan + '\n(' + h.aktor_nama + ')']; }).concat([
    ['Nomor', r.nomor],
    ['Pemohon', r.nama_pemohon + (r.divisi_pemohon ? ' (' + r.divisi_pemohon + ')' : '')],
    ['Kategori', KATEGORI[r.kategori] || r.kategori],
    ['Tanggal', String(r.tanggal).split('-').reverse().join('/')],
    ['Keperluan', r.keperluan],
    ['Rincian', r.rincian.map(function (x) { return x.deskripsi + ': ' + rupiah_(x.nominal); }).join('\n')],
    ['Total', rupiah_(r.total)]
  ]);
  const url = /^https:\/\//.test(atur.URL_HRIS || '') ? atur.URL_HRIS.replace(/\/+$/, '') + '/reimburse.html' : '';
  const judul = t.judul + (pesanan.length ? ' (ada catatan)' : '');
  const pembuka = (pesanan.length ? 'Ada catatan dari yang menyetujui. Baca dulu sebelum transfer. ' : '') + t.pesan;
  const catatan = 'Bukti dan nomor rekening hanya bisa dilihat di HRIS. Email ini hanya pemberitahuan.';
  const ujian = uji ? 'Mode uji. Aslinya untuk: ' + tujuan.join(', ') : '';

  MailApp.sendEmail({
    to: ke.join(','),
    name: 'HRIS KMA',
    subject: ((uji ? '[UJI] ' : '') + '[' + r.nomor + '] ' + judul + ': ' + r.nama_pemohon + ', ' + rupiah_(r.total)).replace(/\s+/g, ' ').slice(0, 200),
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
  console.log('Sisa kuota email hari ini: ' + MailApp.getRemainingDailyQuota() + ', penerima email pengajuan masuk: ' + penerima_(atur, PERAN).length);
  UrlFetchApp.fetch(SUPABASE_URL + '/auth/v1/health', { headers: { apikey: SUPABASE_ANON_KEY }, muteHttpExceptions: true });
}
