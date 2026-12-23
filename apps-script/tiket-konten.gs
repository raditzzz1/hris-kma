// tiket-konten.gs — penerima tiket request konten dari HRIS (halaman tiket.html)
//
// Dipasang di Apps Script yang menempel pada Google Sheets tiket.
// HRIS mengirim data ke doPost(); script ini memeriksa login HRIS pengirim,
// lalu menulis ke tab TIKET KONTEN. Email info dikirim kirimPengingat().
//
// Berkas ini ikut tayang bersama HRIS, jadi JANGAN menaruh rahasia atau email
// PIC di sini. Email PIC dibaca dari tab "PIC".

// ---- Setelan ----
// true  = semua email dialihkan ke pemilik script, bukan ke PIC/pemohon.
// false = email dikirim sungguhan. Ubah hanya saat siap dipakai tim.
const MODE_UJI = false;

const SUPABASE_URL = 'https://lguhgtzqcacqjkckcbth.supabase.co';
// Kunci "anon" memang untuk publik (sama dengan yang ada di halaman HRIS).
const SUPABASE_ANON_KEY = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImxndWhndHpxY2FjcWprY2tjYnRoIiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODIzNTIxNTIsImV4cCI6MjA5NzkyODE1Mn0.hJI-gtGnZvKdIeApSrszdXR9zJI70con4jUVfbuNDHk';

const TAB_TIKET = 'TIKET KONTEN';
const TAB_PIC = 'PIC';
const ZONA = 'Asia/Jakarta';
const JAM_PENGINGAT = 8;       // Pengingat deadline mulai dikirim pukul 08.00 WIB.
const MAKS_HARI_DEADLINE = 180; // Lebih jauh dari ini hampir pasti salah tahun.

// Urutan 19 kolom pertama sama dengan sheet lama. Kolom baru hanya di ujung.
const KOLOM = ['ID', 'Dibuat', 'Nama', 'Divisi', 'Judul', 'Description', 'Timeline', 'Deadline',
  'Reference', 'Output', 'Status', 'PIC', 'Link hasil', 'Prioritas', 'Headline', 'Text Promo',
  'Format', 'Ukuran output', 'Notifikasi PIC',
  'Email PIC', 'Sumber email PIC', 'Email pemohon', 'Akun pengirim', 'Catatan revisi'];
const FORMAT = ['Video', 'Image'];
const PRIORITAS = ['Rendah', 'Normal', 'Tinggi', 'Urgent'];
const STATUS = ['Baru', 'Dikerjakan', 'Revisi', 'Selesai', 'Batal'];
const IKUT_TAB = 'Tab PIC';

// Kesalahan yang pesannya aman dan berguna untuk ditampilkan ke pemohon.
function galat_(pesan) {
  const e = new Error(pesan);
  e.untukPemohon = true;
  return e;
}

// ================================================================
// PINTU MASUK
// ================================================================
function doGet() {
  return ContentService.createTextOutput('Request konten dibuka lewat HRIS.');
}

function doPost(e) {
  let hasil;
  try {
    const kiriman = JSON.parse(e.postData.contents);
    const akun = periksaLogin_(kiriman.token);
    const data = kiriman.data || {};
    if (kiriman.aksi === 'muat') hasil = { pic: daftarPic_(), tiket: daftarTiket_(akun) };
    else if (kiriman.aksi === 'kirim') hasil = buatTiket_(data, akun);
    else if (kiriman.aksi === 'revisi') hasil = mintaRevisi_(data, akun);
    else throw galat_('Permintaan tidak dikenal.');
    hasil.ok = true;
  } catch (err) {
    console.error(err.stack || err.message);
    hasil = {
      ok: false,
      pesan: err.untukPemohon ? err.message : 'Sistem tiket sedang bermasalah. Coba lagi sebentar lagi.'
    };
  }
  return ContentService.createTextOutput(JSON.stringify(hasil)).setMimeType(ContentService.MimeType.JSON);
}

// Web app ini harus terbuka tanpa login Google, jadi pemeriksaan inilah satu-satunya
// penjaga: token diperiksa ke Supabase, lalu status karyawannya harus aktif.
function periksaLogin_(token) {
  const gagal = 'Sesi login HRIS tidak berlaku. Silakan login ulang.';
  if (typeof token !== 'string' || !/^[\w-]+\.[\w-]+\.[\w-]+$/.test(token)) throw galat_(gagal);

  const sidik = Utilities.base64EncodeWebSafe(
    Utilities.computeDigest(Utilities.DigestAlgorithm.SHA_256, token));
  const cache = CacheService.getScriptCache();
  const simpanan = cache.get('login-' + sidik);
  if (simpanan) return JSON.parse(simpanan);

  const opsi = {
    headers: { apikey: SUPABASE_ANON_KEY, Authorization: 'Bearer ' + token },
    muteHttpExceptions: true
  };
  const user = ambilJson_(SUPABASE_URL + '/auth/v1/user', opsi);
  if (!user || !user.id) throw galat_(gagal);
  const baris = ambilJson_(SUPABASE_URL + '/rest/v1/karyawan?select=nama_lengkap,status&id=eq.' +
    encodeURIComponent(user.id), opsi);
  if (!baris || !baris.length || baris[0].status !== 'aktif') {
    throw galat_('Akun HRIS Anda tidak aktif. Hubungi HR jika ini keliru.');
  }
  const akun = { id: user.id, nama: baris[0].nama_lengkap, email: user.email || '' };
  cache.put('login-' + sidik, JSON.stringify(akun), 300); // 5 menit
  return akun;
}

function ambilJson_(url, opsi) {
  const r = UrlFetchApp.fetch(url, opsi);
  const kode = r.getResponseCode();
  if (kode >= 500) throw new Error('Supabase menjawab ' + kode);
  return kode === 200 ? JSON.parse(r.getContentText()) : null;
}

// ================================================================
// BANTUAN
// ================================================================
function tab_(nama) {
  const sh = SpreadsheetApp.getActiveSpreadsheet().getSheetByName(nama);
  if (!sh) throw new Error('Tab "' + nama + '" tidak ditemukan.');
  return sh;
}

function rapi_(v, maks) { return String(v == null ? '' : v).trim().slice(0, maks || 2000); }

// Tanda petik di depan membuat Sheets menyimpan apa adanya. Tanpa ini "9:16"
// berubah menjadi jam 09:16, dan teks berawalan "=" menjadi rumus.
function teks_(v, maks) {
  const s = rapi_(v, maks);
  return s ? "'" + s : '';
}

function emailSah_(s) { return /^[^\s@,;<>"']+@[^\s@,;<>"']+\.[^\s@,;<>"']{2,}$/.test(s); }

// "Ridwan - Graphic Design" (tiket lama) dan "Ridwan" (tab PIC) adalah orang yang sama.
function namaPic_(s) { return String(s || '').split(' - ')[0].trim(); }
function samaPic_(a, b) { return namaPic_(a).toLowerCase() === namaPic_(b).toLowerCase(); }

function hariIni_() { return Utilities.formatDate(new Date(), ZONA, 'yyyy-MM-dd'); }
function selisihHari_(dari, sampai) {
  return Math.round((Date.parse(sampai) - Date.parse(dari)) / 86400000);
}

// Tab PIC: kolom A nama, kolom B email. Satu PIC boleh punya beberapa baris.
function daftarPic_() {
  const hasil = [];
  tab_(TAB_PIC).getDataRange().getDisplayValues().slice(1).forEach(function (r) {
    const nama = rapi_(r[0], 100);
    if (!nama) return;
    let p = hasil.filter(function (x) { return samaPic_(x.nama, nama); })[0];
    if (!p) { p = { nama: nama, email: [] }; hasil.push(p); }
    // Semua kolom sesudah nama dibaca (Email 1, Email 2, dan seterusnya).
    r.slice(1).forEach(function (x) {
      const email = rapi_(x, 200);
      if (emailSah_(email) && p.email.indexOf(email) < 0) p.email.push(email);
    });
  });
  return hasil;
}

function emailDiTab_(pic, daftar) {
  const p = daftar.filter(function (x) { return samaPic_(x.nama, pic); })[0];
  return p ? p.email : [];
}

// Baca semua tiket menjadi objek { baris, 'ID', 'Nama', ... } berisi teks yang tampil.
function bacaTiket_(sh) {
  const n = sh.getLastRow();
  if (n < 2) return [];
  const r = sh.getRange(2, 1, n - 1, KOLOM.length);
  const tampil = r.getDisplayValues(), nilai = r.getValues();
  const zonaSheet = SpreadsheetApp.getActiveSpreadsheet().getSpreadsheetTimeZone();
  const kolLink = KOLOM.indexOf('Link hasil'), kolDeadline = KOLOM.indexOf('Deadline');
  const tautan = sh.getRange(2, kolLink + 1, n - 1, 1).getRichTextValues();
  return tampil.map(function (b, i) {
    const t = { baris: i + 2 };
    KOLOM.forEach(function (k, j) { t[k] = String(b[j]).trim(); });
    const d = nilai[i][kolDeadline];
    if (d instanceof Date) t['Deadline'] = Utilities.formatDate(d, zonaSheet, 'yyyy-MM-dd');
    const l = tautan[i][0];
    t['Link hasil'] = (l && l.getLinkUrl()) || t['Link hasil'];
    return t;
  }).filter(function (t) { return t['ID']; });
}

function jumlahRevisi_(t) {
  return t['Catatan revisi'] ? t['Catatan revisi'].split('\n').length : 0;
}

// ================================================================
// AKSI DARI HRIS
// ================================================================
function daftarTiket_(akun) {
  return bacaTiket_(tab_(TAB_TIKET)).map(function (t) {
    return {
      id: t['ID'], dibuat: t['Dibuat'], nama: t['Nama'], divisi: t['Divisi'], judul: t['Judul'],
      deskripsi: t['Description'], timeline: t['Timeline'], deadline: t['Deadline'],
      referensi: t['Reference'], output: t['Output'], status: t['Status'], pic: t['PIC'],
      hasil: t['Link hasil'], prioritas: t['Prioritas'] || 'Normal', headline: t['Headline'],
      textPromo: t['Text Promo'], format: t['Format'], ukuran: t['Ukuran output'],
      revisi: t['Catatan revisi'],
      milikSaya: milik_(t, akun)
    };
  });
}

function tandaAkun_(akun) { return akun.nama + ' (' + akun.id + ')'; }
// Dicocokkan lewat ID, supaya tetap benar walau nama di HRIS berubah.
function milik_(t, akun) { return t['Akun pengirim'].slice(-(akun.id.length + 2)) === '(' + akun.id + ')'; }

function periksaIsian_(d) {
  const wajib = { nama: 'Nama pemohon', emailPemohon: 'Email pemohon', divisi: 'Divisi',
    judul: 'Judul', deskripsi: 'Deskripsi', timeline: 'Timeline', deadline: 'Deadline',
    format: 'Format', ukuran: 'Ukuran output', output: 'Jumlah dan detail output' };
  const kosong = Object.keys(wajib).filter(function (k) { return !rapi_(d[k]); })
    .map(function (k) { return wajib[k]; });
  if (kosong.length) throw galat_('Belum diisi: ' + kosong.join(', ') + '.');
  if (!emailSah_(rapi_(d.emailPemohon))) throw galat_('Email pemohon tidak benar.');
  if (FORMAT.indexOf(d.format) < 0) throw galat_('Format harus Video atau Image.');

  const deadline = rapi_(d.deadline);
  if (!/^\d{4}-\d{2}-\d{2}$/.test(deadline) || isNaN(Date.parse(deadline))) {
    throw galat_('Tanggal deadline tidak benar.');
  }
  const sisa = selisihHari_(hariIni_(), deadline);
  if (sisa < 0) throw galat_('Deadline sudah lewat. Pilih hari ini atau sesudahnya.');
  if (sisa > MAKS_HARI_DEADLINE) {
    throw galat_('Deadline lebih dari ' + MAKS_HARI_DEADLINE + ' hari lagi. Periksa tahunnya.');
  }
}

function buatTiket_(d, akun) {
  periksaIsian_(d);
  const pic = rapi_(d.pic, 100);
  let emailPic = pic ? rapi_(d.emailPic, 200) : '';
  let sumber = '';
  if (pic) {
    const terdaftar = emailDiTab_(pic, daftarPic_());
    if (!emailPic && terdaftar.length) emailPic = terdaftar[0];
    // PIC di tab PIC boleh belum punya email: pengelola yang dikabari dulu.
    const adaDiTab = daftarPic_().some(function (p) { return samaPic_(p.nama, pic); });
    if (!emailPic && !adaDiTab) throw galat_('Email PIC belum diisi.');
    if (emailPic && !emailSah_(emailPic)) throw galat_('Email PIC tidak benar.');
    // Email manual dikunci ke nama PIC-nya, supaya tidak terbawa kalau PIC diganti di sheet.
    sumber = !emailPic || terdaftar.indexOf(emailPic) > -1 ? IKUT_TAB : 'Manual: ' + namaPic_(pic);
  }

  const lock = LockService.getScriptLock();
  lock.waitLock(20000);
  try {
    // Kiriman yang sama (tombol ditekan ulang, jaringan putus) tidak membuat tiket kembar.
    const cache = CacheService.getScriptCache();
    const kunci = 'kirim-' + akun.id + '-' + rapi_(d.kunci, 60);
    const pernah = d.kunci && cache.get(kunci);
    if (pernah) return { id: pernah };

    const sh = tab_(TAB_TIKET);
    const id = nomorBaru_(sh);
    const isi = {
      'ID': id, 'Dibuat': new Date(), 'Deadline': rapi_(d.deadline), 'Status': 'Baru',
      'Nama': teks_(d.nama, 100), 'Divisi': teks_(d.divisi, 100), 'Judul': teks_(d.judul, 200),
      'Description': teks_(d.deskripsi), 'Timeline': teks_(d.timeline, 500),
      'Reference': teks_(d.referensi), 'Output': teks_(d.output, 500), 'PIC': teks_(pic),
      'Prioritas': PRIORITAS.indexOf(d.prioritas) > -1 ? d.prioritas : 'Normal',
      'Headline': teks_(d.headline), 'Text Promo': teks_(d.textPromo),
      'Format': d.format, 'Ukuran output': teks_(d.ukuran),
      'Email PIC': teks_(emailPic), 'Sumber email PIC': teks_(sumber),
      'Email pemohon': teks_(d.emailPemohon, 200), 'Akun pengirim': teks_(tandaAkun_(akun))
    };
    sh.appendRow(KOLOM.map(function (k) { return isi[k] == null ? '' : isi[k]; }));
    SpreadsheetApp.flush();
    if (d.kunci) cache.put(kunci, id, 21600);
    return { id: id };
  } finally {
    lock.releaseLock();
  }
}

// Nomor terakhir diingat terpisah dari sheet, jadi menghapus baris tidak membuat nomor kembar.
function nomorBaru_(sh) {
  const props = PropertiesService.getScriptProperties();
  let maks = Number(props.getProperty('NOMOR_TERAKHIR')) || 0;
  sh.getRange(1, 1, Math.max(sh.getLastRow(), 1), 1).getDisplayValues().forEach(function (r) {
    const m = /^TK-(\d+)$/.exec(r[0]);
    if (m) maks = Math.max(maks, Number(m[1]));
  });
  props.setProperty('NOMOR_TERAKHIR', String(maks + 1));
  return 'TK-' + String(maks + 1).padStart(4, '0');
}

function mintaRevisi_(d, akun) {
  const catatan = rapi_(d.catatan, 1000).replace(/\s+/g, ' ');
  if (!catatan) throw galat_('Tulis dulu apa yang perlu direvisi.');
  const lock = LockService.getScriptLock();
  lock.waitLock(20000);
  try {
    const sh = tab_(TAB_TIKET);
    const t = bacaTiket_(sh).filter(function (x) { return x['ID'] === d.id; })[0];
    if (!t) throw galat_('Tiket tidak ditemukan.');
    if (!milik_(t, akun)) throw galat_('Hanya pengirim tiket yang bisa meminta revisi.');
    if (t['Status'] !== 'Selesai') throw galat_('Revisi hanya bisa diminta untuk tiket yang sudah selesai.');
    const baru = Utilities.formatDate(new Date(), ZONA, 'dd/MM/yyyy HH:mm') + ' - ' + catatan;
    sh.getRange(t.baris, KOLOM.indexOf('Catatan revisi') + 1)
      .setValue(teks_((t['Catatan revisi'] ? t['Catatan revisi'] + '\n' : '') + baru, 20000));
    sh.getRange(t.baris, KOLOM.indexOf('Status') + 1).setValue('Revisi');
    SpreadsheetApp.flush();
    return { id: t['ID'] };
  } finally {
    lock.releaseLock();
  }
}

// ================================================================
// EMAIL INFO
// ================================================================
// Jalankan sekali dari editor untuk menyiapkan kolom baru dan pilihan di sheet.
function siapkanSheet() {
  const sh = tab_(TAB_TIKET);
  if (sh.getMaxColumns() < KOLOM.length) {
    sh.insertColumnsAfter(sh.getMaxColumns(), KOLOM.length - sh.getMaxColumns());
  }
  const lama = sh.getRange(1, 1, 1, 19).getDisplayValues()[0];
  lama.forEach(function (h, i) {
    if (h !== KOLOM[i]) throw new Error('Judul kolom ' + (i + 1) + ' adalah "' + h + '", seharusnya "' + KOLOM[i] + '".');
  });
  sh.getRange(1, 1, 1, KOLOM.length).setValues([KOLOM]).setFontWeight('bold').setBackground('#E8F3F9');
  sh.setFrozenRows(1);
  const pilihan = function (kolom, aturan) {
    sh.getRange(2, KOLOM.indexOf(kolom) + 1, sh.getMaxRows() - 1, 1).setDataValidation(aturan.build());
  };
  pilihan('Status', SpreadsheetApp.newDataValidation().requireValueInList(STATUS, true));
  pilihan('Prioritas', SpreadsheetApp.newDataValidation().requireValueInList(PRIORITAS, true));
  // Pilihan PIC mengikuti tab PIC, tetapi nama lain tetap boleh diketik.
  pilihan('PIC', SpreadsheetApp.newDataValidation()
    .requireValueInRange(tab_(TAB_PIC).getRange('A2:A'), true).setAllowInvalid(true));
}

// Jalankan sekali dari editor untuk mengaktifkan email otomatis.
function pasangPengingat() {
  hentikanPengingat();
  // Akun ini menjadi pengirim sekaligus penerima info untuk pengelola.
  PropertiesService.getScriptProperties().setProperty('PENGELOLA', Session.getEffectiveUser().getEmail());
  ScriptApp.newTrigger('kirimPengingat').timeBased().everyMinutes(10).create();
  kirimPengingat();
}

function hentikanPengingat() {
  ScriptApp.getProjectTriggers().forEach(function (t) {
    if (t.getHandlerFunction() === 'kirimPengingat') ScriptApp.deleteTrigger(t);
  });
}

function tahap_(sisa) {
  if (sisa < 0) return 'Lewat deadline';
  return { 0: 'Deadline hari ini', 1: 'Deadline besok', 3: 'Deadline 3 hari lagi' }[sisa] || '';
}

// Alamat PIC saat ini: ikut tab PIC, kecuali diketik manual untuk PIC yang masih sama.
function alamatPic_(t, daftar) {
  const s = t['Sumber email PIC'];
  if (s.indexOf('Manual: ') === 0 && samaPic_(s.slice(8), t['PIC']) && emailSah_(t['Email PIC'])) return t['Email PIC'];
  const terdaftar = emailDiTab_(t['PIC'], daftar);
  return terdaftar.indexOf(t['Email PIC']) > -1 ? t['Email PIC'] : (terdaftar[0] || '');
}

// Menentukan email yang perlu dikirim untuk satu tiket: { ke, jenis, pesan, catat }.
// `catat` ditulis di kolom Notifikasi PIC supaya email yang sama tidak terkirim dua kali.
function perluKirim_(t, daftar, hariIni, jam, pengelola) {
  const sudah = t['Notifikasi PIC'].split('\n').map(function (x) {
    return x.replace(/ - [^,]*/, '').trim(); // catatan lama: "Tugas baru: Ridwan - Graphic Design"
  });
  const belum = function (k) { return sudah.indexOf(k) < 0; };
  const n = jumlahRevisi_(t), status = t['Status'], pemohon = t['Email pemohon'];
  const pic = namaPic_(t['PIC']), email = pic ? alamatPic_(t, daftar) : '';
  const keluar = [];

  if (status === 'Batal' || (status === 'Selesai' && t['Link hasil'])) {
    const k = (status === 'Batal' ? 'Batal' : 'Selesai') + ' ke pemohon' + (n ? ' setelah revisi ' + n : '');
    if (emailSah_(pemohon) && belum(k)) {
      keluar.push({ ke: pemohon, sapa: t['Nama'], jenis: status === 'Batal' ? 'Tiket dibatalkan' : 'Tiket selesai',
        pesan: status === 'Batal' ? 'Tiket request konten Anda dibatalkan.'
          : 'Tiket request konten Anda sudah selesai.\nHasil: ' + t['Link hasil'] +
            '\nKalau perlu perbaikan, klik "Minta revisi" di halaman Request Konten HRIS.', catat: [k] });
    }
    return keluar;
  }

  // Tanpa PIC atau tanpa email PIC, semua info dialihkan ke pengelola supaya tidak hilang.
  // Catatannya dibedakan, jadi PIC tetap dikabari begitu emailnya diisi.
  const alih = !email, ke = email || pengelola, sapa = alih ? '' : pic;
  const siapa = alih ? (pic || 'tanpa PIC') + ' lewat pengelola' : pic;
  const titip = !alih ? '' : pic ? '\nPIC tiket ini (' + pic + ') belum punya email di tab PIC. Tolong teruskan kepadanya.'
    : '\nTiket ini belum punya PIC. Pilih PIC di sheet supaya tugasnya terkirim.';

  if (status === 'Selesai') { // selesai tanpa link hasil
    const k = 'Link hasil belum diisi: ' + siapa + (n ? ', revisi ' + n : '');
    if (belum(k)) {
      keluar.push({ ke: ke, sapa: sapa, jenis: 'Link hasil belum diisi',
        pesan: 'Tiket ini sudah ditandai Selesai, tetapi Link hasil masih kosong. Pemohon baru dikabari setelah link diisi.' + titip,
        catat: [k] });
    }
    return keluar;
  }

  const sisa = selisihHari_(hariIni, t['Deadline']);
  const tahap = isNaN(sisa) ? '' : tahap_(sisa);
  const kTahap = tahap ? tahap + ': ' + siapa + ', ' + t['Deadline'] : '';
  const kBaru = !alih ? 'Tugas baru: ' + pic : pic ? 'Email PIC belum ada: ' + pic : 'Belum ada PIC';
  const kRevisi = 'Revisi ' + n + ': ' + siapa;
  if (belum(kBaru)) {
    keluar.push({ ke: ke, sapa: sapa, jenis: !alih ? 'Tugas baru' : pic ? 'Email PIC belum ada' : 'Tiket belum punya PIC',
      pesan: (alih ? 'Ada tiket konten yang perlu diteruskan.' : 'Ada tiket konten baru untuk Anda.') +
      (tahap ? ' Perhatikan: ' + tahap.toLowerCase() + '.' : '') + titip,
      catat: [kBaru].concat(kTahap || [], status === 'Revisi' ? kRevisi : []) });
  } else if (status === 'Revisi' && belum(kRevisi)) {
    keluar.push({ ke: ke, sapa: sapa, jenis: 'Revisi', pesan: 'Pemohon meminta revisi.' +
      (n ? '\nCatatan: ' + t['Catatan revisi'].split('\n').pop() : '') + titip, catat: [kRevisi] });
  } else if (kTahap && jam >= JAM_PENGINGAT && belum(kTahap)) {
    keluar.push({ ke: ke, sapa: sapa, jenis: tahap, pesan: tahap + ' untuk tiket ini.' + titip, catat: [kTahap] });
  }
  return keluar;
}

function kirimPengingat() {
  // Satu akun tidak bisa menghapus pengingat milik akun lain. Pengingat dari akun
  // selain pengelola dibiarkan jalan tanpa mengirim apa pun.
  const akunIni = Session.getEffectiveUser().getEmail();
  if (!akunIni || PropertiesService.getScriptProperties().getProperty('PENGELOLA') !== akunIni) return;
  const lock = LockService.getScriptLock();
  if (!lock.tryLock(5000)) return;
  try {
    const ss = SpreadsheetApp.getActiveSpreadsheet(), sh = tab_(TAB_TIKET);
    const daftar = daftarPic_();
    const pengelola = Session.getEffectiveUser().getEmail();
    const jam = Number(Utilities.formatDate(new Date(), ZONA, 'H'));
    const kolLog = KOLOM.indexOf('Notifikasi PIC') + 1;
    bacaTiket_(sh).forEach(function (t) {
      perluKirim_(t, daftar, hariIni_(), jam, pengelola).forEach(function (m) {
        try {
          if (MailApp.getRemainingDailyQuota() < 1) throw new Error('Kuota email harian habis');
          // Baris bisa bergeser kalau sheet diurutkan saat script berjalan.
          if (sh.getRange(t.baris, 1).getDisplayValue() !== t['ID']) throw new Error('Baris tiket bergeser');
          MailApp.sendEmail({
            to: MODE_UJI ? pengelola : m.ke,
            name: 'Tiket Konten Genio',
            subject: ((MODE_UJI ? '[UJI] ' : '') + '[' + t['ID'] + '] ' + m.jenis + ': ' + t['Judul'])
              .replace(/\s+/g, ' ').slice(0, 200),
            body: isiEmail_(t, m, ss.getUrl(), pengelola)
          });
          t['Notifikasi PIC'] = (t['Notifikasi PIC'] ? t['Notifikasi PIC'] + '\n' : '') + m.catat.join('\n');
          sh.getRange(t.baris, kolLog).setValue(t['Notifikasi PIC']);
        } catch (e) {
          console.error(t['ID'] + ': ' + e.message);
        }
      });
    });
  } finally {
    lock.releaseLock();
  }
}

function isiEmail_(t, m, urlSheet, pengelola) {
  const rincian = ['Judul', 'Nama', 'Divisi', 'Prioritas', 'Timeline', 'Description', 'Headline',
    'Text Promo', 'Format', 'Ukuran output', 'Output', 'Reference']
    .filter(function (k) { return t[k]; })
    .map(function (k) { return ({ Nama: 'Pemohon', Description: 'Deskripsi', Reference: 'Referensi' }[k] || k) + ': ' + t[k]; });
  const untukPemohon = m.ke === t['Email pemohon'] && /^Tiket (selesai|dibatalkan)$/.test(m.jenis);
  return (MODE_UJI ? '(Mode uji. Aslinya untuk: ' + m.ke + ')\n\n' : '') +
    'Halo' + (m.sapa ? ' ' + m.sapa : '') + ',\n\n' + m.pesan + '\n\n' +
    'Tiket: ' + t['ID'] + '\nDeadline: ' + t['Deadline'] + '\nStatus: ' + t['Status'] + '\n' +
    rincian.join('\n') + (untukPemohon ? '' : '\n\nSheet tiket: ' + urlSheet);
}
