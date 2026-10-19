package app.alkyo.webreader

import android.app.Activity
import android.app.AlarmManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.database.sqlite.SQLiteDatabase
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.documentfile.provider.DocumentFile
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.zip.ZipEntry
import java.util.zip.ZipInputStream
import java.util.zip.ZipOutputStream

private const val TAG = "WebVoxBackup"

/**
 * Backs up the app database and shared preferences to a user-selected folder
 * (via the Storage Access Framework) and restores them after a reinstall.
 *
 * The folder permission does not survive an uninstall, so after reinstalling
 * the user selects the same folder again; [listBackups] then finds the files
 * that were written there.
 */
class BackupManager(private val activity: Activity) {
    companion object {
        private const val PREFS = "webvox_backup_prefs"
        private const val KEY_TREE_URI = "backup_tree_uri"
        private const val KEY_FOLDER_NAME = "backup_folder_name"
        private const val KEY_LAST_BACKUP = "last_backup_time"
        private const val KEY_LAST_NAME = "last_backup_name"

        private const val BACKUP_PREFIX = "webvox-backup-"
        private const val DB_NAME = "web_reader.db"
        private const val PREFS_XML = "FlutterSharedPreferences.xml"
        private const val META = "meta.txt"

        private const val AUTO_INTERVAL_MS = 30 * 60 * 1000L
        private const val MIN_PAUSE_INTERVAL_MS = 10 * 60 * 1000L
        private const val MAX_BACKUPS = 10
    }

    private val prefs =
        activity.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    private val executor = Executors.newSingleThreadExecutor()
    private val busy = AtomicBoolean(false)
    private val mainHandler = Handler(Looper.getMainLooper())
    private var autoRunnable: Runnable? = null

    // ─── State ───────────────────────────────────────────────────────────────

    fun hasFolder(): Boolean {
        val uri = prefs.getString(KEY_TREE_URI, null) ?: return false
        // The persisted permission is lost on uninstall/reinstall (and when
        // preferences are restored onto another device), so verify it still
        // exists before claiming the folder is usable.
        val granted = activity.contentResolver.persistedUriPermissions.any {
            it.uri.toString() == uri && it.isReadPermission && it.isWritePermission
        }
        if (!granted) {
            prefs.edit().remove(KEY_TREE_URI).remove(KEY_FOLDER_NAME).apply()
            return false
        }
        return true
    }

    fun folderName(): String = prefs.getString(KEY_FOLDER_NAME, "") ?: ""

    fun lastBackupMillis(): Long = prefs.getLong(KEY_LAST_BACKUP, 0L)

    private fun treeUriOrNull(): Uri? =
        prefs.getString(KEY_TREE_URI, null)?.let { Uri.parse(it) }

    fun info(): Map<String, Any?> = mapOf(
        "hasFolder" to hasFolder(),
        "folderName" to folderName(),
        "lastBackupMillis" to lastBackupMillis(),
        "lastBackupName" to (prefs.getString(KEY_LAST_NAME, "") ?: ""),
    )

    /** Persists the tree URI chosen by the user and returns its display name. */
    fun saveSelectedTree(uri: Uri): String {
        try {
            activity.contentResolver.takePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
            )
        } catch (e: Exception) {
            // Some providers do not support persistable permissions; the
            // selection still works for this session if the grant is valid.
            Log.w(TAG, "Could not persist tree permission", e)
        }
        val name =
            DocumentFile.fromTreeUri(activity, uri)?.name
                ?: uri.lastPathSegment
                ?: "Backup folder"
        prefs.edit()
            .putString(KEY_TREE_URI, uri.toString())
            .putString(KEY_FOLDER_NAME, name)
            .apply()
        return name
    }

    // ─── Automatic scheduling ────────────────────────────────────────────────

    /** Starts a repeating backup check while the app is in the foreground. */
    fun startAutoSchedule() {
        stopAutoSchedule()
        val runnable = object : Runnable {
            override fun run() {
                maybeAutoBackup(force = false)
                mainHandler.postDelayed(this, AUTO_INTERVAL_MS)
            }
        }
        autoRunnable = runnable
        mainHandler.postDelayed(runnable, AUTO_INTERVAL_MS)
    }

    fun stopAutoSchedule() {
        autoRunnable?.let { mainHandler.removeCallbacks(it) }
        autoRunnable = null
    }

    /**
     * Runs a backup when enough time has elapsed since the last one.
     * [force] uses the shorter pause threshold (for onPause).
     */
    fun maybeAutoBackup(force: Boolean) {
        if (!hasFolder()) return
        val elapsed = System.currentTimeMillis() - lastBackupMillis()
        val threshold = if (force) MIN_PAUSE_INTERVAL_MS else AUTO_INTERVAL_MS
        if (elapsed < threshold) return
        backupNow { }
    }

    // ─── Backup ──────────────────────────────────────────────────────────────

    fun backupNow(callback: (Map<String, Any?>?) -> Unit) {
        if (!hasFolder()) {
            callback(mapOf("error" to "no_folder"))
            return
        }
        if (!busy.compareAndSet(false, true)) {
            callback(mapOf("error" to "busy"))
            return
        }
        executor.execute {
            val result = try {
                performBackup()
            } catch (e: Exception) {
                Log.e(TAG, "Backup failed", e)
                mapOf("error" to (e.message ?: "backup_failed"))
            }
            busy.set(false)
            mainHandler.post { callback(result) }
        }
    }

    private fun performBackup(): Map<String, Any?> {
        val tree = treeUriOrNull()?.let { DocumentFile.fromTreeUri(activity, it) }
            ?: return mapOf("error" to "no_folder")
        if (!tree.canWrite()) return mapOf("error" to "no_write_permission")

        // Keep the folder tidy before adding the new archive.
        pruneOldBackups(tree, keep = MAX_BACKUPS - 1)

        val stamp = SimpleDateFormat("yyyyMMdd-HHmmss", Locale.US).format(Date())
        val fileName = "$BACKUP_PREFIX$stamp.zip"

        // A fresh install may not have created the database yet — still back
        // up the preferences in that case.
        val snapshot = snapshotDatabase()

        val zipFile = File(activity.cacheDir, fileName)
        try {
            ZipOutputStream(FileOutputStream(zipFile)).use { zos ->
                if (snapshot != null) {
                    addEntry(zos, DB_NAME, snapshot.main)
                    snapshot.wal?.let { addEntry(zos, "$DB_NAME-wal", it) }
                    snapshot.shm?.let { addEntry(zos, "$DB_NAME-shm", it) }
                }

                val prefsFile = File(
                    activity.applicationInfo.dataDir,
                    "shared_prefs/$PREFS_XML",
                )
                if (prefsFile.exists()) {
                    addEntry(zos, PREFS_XML, prefsFile)
                }

                val meta = buildString {
                    append("created=").append(System.currentTimeMillis()).append('\n')
                    append("version=").append(appVersionName()).append('\n')
                }
                zos.putNextEntry(ZipEntry(META))
                zos.write(meta.toByteArray())
                zos.closeEntry()
            }

            val doc = tree.createFile("application/zip", fileName)
                ?: return mapOf("error" to "create_failed")
            activity.contentResolver.openOutputStream(doc.uri)?.use { out ->
                FileInputStream(zipFile).use { it.copyTo(out) }
            } ?: return mapOf("error" to "open_failed")

            val now = System.currentTimeMillis()
            prefs.edit()
                .putLong(KEY_LAST_BACKUP, now)
                .putString(KEY_LAST_NAME, fileName)
                .apply()
            return mapOf(
                "name" to fileName,
                "time" to now,
                "size" to doc.length(),
            )
        } finally {
            zipFile.delete()
            snapshot?.cleanup()
        }
    }

    private class DbSnapshot(
        val main: File,
        val wal: File?,
        val shm: File?,
        private val tempDir: File?,
    ) {
        fun cleanup() {
            tempDir?.deleteRecursively()
        }
    }

    /**
     * Creates a consistent database snapshot. On Android 9+ SQLite can write a
     * full snapshot with `VACUUM INTO`; older versions fall back to copying the
     * database and its WAL/SHM companions.
     */
    private fun snapshotDatabase(): DbSnapshot? {
        val dbFile = activity.getDatabasePath(DB_NAME)
        if (!dbFile.exists()) return null

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val outDir = File(activity.cacheDir, "snapshot_db")
            outDir.deleteRecursively()
            outDir.mkdirs()
            val snapshot = File(outDir, DB_NAME)
            try {
                val target = snapshot.absolutePath.replace("'", "''")
                SQLiteDatabase.openDatabase(
                    dbFile.absolutePath,
                    null,
                    SQLiteDatabase.OPEN_READWRITE,
                ).use { db ->
                    db.execSQL("VACUUM INTO '$target'")
                }
                if (snapshot.exists()) {
                    return DbSnapshot(snapshot, null, null, outDir)
                }
            } catch (e: Exception) {
                Log.w(TAG, "VACUUM INTO failed, copying database files instead", e)
                outDir.deleteRecursively()
            }
        }

        val outDir = File(activity.cacheDir, "snapshot_db_copy")
        outDir.deleteRecursively()
        outDir.mkdirs()
        val main = File(outDir, DB_NAME)
        dbFile.copyTo(main, overwrite = true)
        val wal = File(dbFile.path + "-wal")
            .takeIf { it.exists() }
            ?.also { it.copyTo(File(outDir, "$DB_NAME-wal"), overwrite = true) }
        val shm = File(dbFile.path + "-shm")
            .takeIf { it.exists() }
            ?.also { it.copyTo(File(outDir, "$DB_NAME-shm"), overwrite = true) }
        return DbSnapshot(
            main,
            wal?.let { File(outDir, "$DB_NAME-wal") },
            shm?.let { File(outDir, "$DB_NAME-shm") },
            outDir,
        )
    }

    private fun addEntry(zos: ZipOutputStream, name: String, file: File) {
        zos.putNextEntry(ZipEntry(name))
        FileInputStream(file).use { it.copyTo(zos) }
        zos.closeEntry()
    }

    private fun pruneOldBackups(tree: DocumentFile, keep: Int) {
        val backups = tree.listFiles()
            .filter { it.isFile && (it.name?.startsWith(BACKUP_PREFIX) == true) }
            .sortedByDescending { it.lastModified() }
        backups.drop(keep.coerceAtLeast(0)).forEach { runCatching { it.delete() } }
    }

    // ─── Listing / restore ───────────────────────────────────────────────────

    fun listBackups(callback: (List<Map<String, Any?>>) -> Unit) {
        executor.execute {
            val tree = treeUriOrNull()?.let { DocumentFile.fromTreeUri(activity, it) }
            val list = try {
                tree?.listFiles()
                    ?.filter {
                        it.isFile && (it.name?.startsWith(BACKUP_PREFIX) == true)
                    }
                    ?.sortedByDescending { it.lastModified() }
                    ?.map {
                        mapOf(
                            "name" to (it.name ?: ""),
                            "time" to it.lastModified(),
                            "size" to it.length(),
                        )
                    }
                    ?: emptyList()
            } catch (e: Exception) {
                Log.e(TAG, "Listing backups failed", e)
                emptyList()
            }
            mainHandler.post { callback(list) }
        }
    }

    fun restoreBackup(fileName: String, callback: (Map<String, Any?>?) -> Unit) {
        executor.execute {
            val result = try {
                performRestore(fileName)
            } catch (e: Exception) {
                Log.e(TAG, "Restore failed", e)
                mapOf("error" to (e.message ?: "restore_failed"))
            }
            mainHandler.post { callback(result) }
        }
    }

    private fun performRestore(fileName: String): Map<String, Any?> {
        val tree = treeUriOrNull()?.let { DocumentFile.fromTreeUri(activity, it) }
            ?: return mapOf("error" to "no_folder")
        val doc = tree.findFile(fileName)
            ?: return mapOf("error" to "backup_not_found")

        val tmpZip = File(activity.cacheDir, "restore.zip")
        val extractDir = File(activity.cacheDir, "restore_extract")
        try {
            activity.contentResolver.openInputStream(doc.uri)?.use { input ->
                FileOutputStream(tmpZip).use { input.copyTo(it) }
            } ?: return mapOf("error" to "open_failed")

            extractDir.deleteRecursively()
            extractDir.mkdirs()
            val allowed = setOf(
                DB_NAME,
                "$DB_NAME-wal",
                "$DB_NAME-shm",
                PREFS_XML,
                META,
            )
            ZipInputStream(FileInputStream(tmpZip)).use { zis ->
                var entry = zis.nextEntry
                while (entry != null) {
                    if (entry.name !in allowed) {
                        throw IOException("Unexpected backup entry: ${entry.name}")
                    }
                    val out = File(extractDir, entry.name)
                    out.parentFile?.mkdirs()
                    FileOutputStream(out).use { zis.copyTo(it) }
                    zis.closeEntry()
                    entry = zis.nextEntry
                }
            }

            val restoredDb = File(extractDir, DB_NAME)
            val restoredPrefs = File(extractDir, PREFS_XML)
            if (!restoredDb.exists() && !restoredPrefs.exists()) {
                return mapOf("error" to "empty_backup")
            }

            if (restoredDb.exists()) {
                val dbTarget = activity.getDatabasePath(DB_NAME)
                dbTarget.parentFile?.mkdirs()
                File(dbTarget.path + "-wal").delete()
                File(dbTarget.path + "-shm").delete()
                restoredDb.copyTo(dbTarget, overwrite = true)
                File(extractDir, "$DB_NAME-wal")
                    .takeIf { it.exists() }
                    ?.copyTo(File(dbTarget.path + "-wal"), overwrite = true)
                File(extractDir, "$DB_NAME-shm")
                    .takeIf { it.exists() }
                    ?.copyTo(File(dbTarget.path + "-shm"), overwrite = true)
            }

            if (restoredPrefs.exists()) {
                val prefsTarget = File(
                    activity.applicationInfo.dataDir,
                    "shared_prefs/$PREFS_XML",
                )
                prefsTarget.parentFile?.mkdirs()
                restoredPrefs.copyTo(prefsTarget, overwrite = true)
            }

            return mapOf(
                "name" to fileName,
                "restoredAt" to System.currentTimeMillis(),
            )
        } finally {
            tmpZip.delete()
            extractDir.deleteRecursively()
        }
    }

    /** Relaunches the app in a fresh process so restored data is loaded. */
    fun restartApp() {
        try {
            val launch = activity.packageManager.getLaunchIntentForPackage(
                activity.packageName,
            ) ?: Intent(activity, MainActivity::class.java)
            launch.addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK,
            )
            val pending = PendingIntent.getActivity(
                activity,
                7402,
                launch,
                PendingIntent.FLAG_CANCEL_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val alarm =
                activity.getSystemService(Context.ALARM_SERVICE) as AlarmManager
            alarm.set(
                AlarmManager.RTC,
                System.currentTimeMillis() + 600,
                pending,
            )
        } catch (e: Exception) {
            Log.w(TAG, "Could not schedule restart", e)
        }
        mainHandler.postDelayed({
            activity.finishAffinity()
            Runtime.getRuntime().exit(0)
        }, 300)
    }

    private fun appVersionName(): String {
        return try {
            val info = activity.packageManager.getPackageInfo(
                activity.packageName,
                0,
            )
            info.versionName ?: ""
        } catch (_: Exception) {
            ""
        }
    }
}
