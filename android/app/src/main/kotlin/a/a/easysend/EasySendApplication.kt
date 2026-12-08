package a.a.easysend

import android.app.ActivityManager
import android.app.Application
import android.content.Context
import android.content.Intent
import android.media.MediaScannerConnection
import android.net.wifi.WifiManager
import android.os.Build
import android.os.StatFs
import dev.about.About
import dev.updater.Updater
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Holds the multicast lock for as long as discovery is running.
 *
 * Wi-Fi hardware drops multicast and broadcast frames unless something asks it
 * not to, and discovery is built on both: announces every five seconds and the
 * query a newcomer sends to be answered at once.
 *
 * The lock used to belong to MainActivity and was released in its onDestroy.
 * That tied it to the lifetime of a screen while the thing that needs it — the
 * Dart isolate running discovery — outlives any screen: with background
 * receiving on, the Activity can be destroyed while the process keeps working,
 * and the two halves then disagreed in silence, Dart going on believing it held
 * a lock that Android had taken back. Whoever needs it should own it, so it
 * lives here, where the process does, and is released only when discovery says
 * it has stopped.
 */
class EasySendApplication : Application() {

    private var multicastLock: WifiManager.MulticastLock? = null
    private lateinit var serviceChannel: MethodChannel
    private var activity: MainActivity? = null
    lateinit var flutterEngine: FlutterEngine
        private set

    companion object {
        private const val SERVICE_PREFS = "easysend_service"
        private const val SERVICE_TIMED_OUT = "timed_out"
        private const val CHANNEL = "easysend/service"
    }

    /**
     * The engine is built here so it outlives any Activity, but Dart is
     * deliberately not started here.
     *
     * `main()` talks to the platform before `runApp` — `SystemChrome` and the
     * notification plugin among others — and those calls only have an answering
     * end once an Activity is attached and `GeneratedPluginRegistrant` has run.
     * Starting the entrypoint from `onCreate` raced the first Activity into
     * existence: usually Dart lost the race while loading settings and themes
     * off disk and everything worked, but when it won, `await
     * SystemChrome.setPreferredOrientations` never returned and the app sat on
     * its splash screen for good.
     *
     * `FlutterActivityAndFragmentDelegate.doInitialFlutterViewRun` starts the
     * entrypoint itself whenever the engine is not already executing Dart, so
     * the first Activity does it in the right order. The engine still belongs
     * to the process, and Dart keeps running after that Activity is destroyed.
     */
    override fun onCreate() {
        super.onCreate()
        flutterEngine = FlutterEngine(this)
        serviceChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        serviceChannel.setMethodCallHandler { call, result ->
            try {
                handle(call, result)
            } catch (e: Exception) {
                result.error("easysend", e.message, call.method)
            }
        }
    }

    fun attachActivity(value: MainActivity) {
        activity = value
    }

    fun detachActivity(value: MainActivity) {
        if (activity === value) activity = null
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            // The start-up update check is ../updater's own flag, kept in the
            // module's preferences rather than in this app's settings file, so
            // the switch in Dart reads and writes it through here. It governs
            // the check at launch alone: the About dialog's button still works.
            "updateCheckEnabled" -> result.success(Updater.isEnabled(this))

            "setUpdateCheckEnabled" -> {
                Updater.setEnabled(this, call.argument<Boolean>("enabled") ?: true)
                result.success(true)
            }

            "start", "update" -> {
                val intent = Intent(this, TransferService::class.java).apply {
                    action = if (call.method == "start") {
                        TransferService.ACTION_START
                    } else {
                        TransferService.ACTION_UPDATE
                    }
                    putExtra(TransferService.EXTRA_TITLE, call.argument<String>("title"))
                    putExtra(TransferService.EXTRA_TEXT, call.argument<String>("text"))
                    putExtra(TransferService.EXTRA_PROGRESS, call.argument<Int>("progress") ?: -1)
                    // Every argument the notification is built from has to be
                    // carried here: the service reads the Intent, not the call.
                    putExtra(
                        TransferService.EXTRA_STOP_LABEL,
                        call.argument<String>("stopLabel"),
                    )
                    putExtra(
                        TransferService.EXTRA_EXIT_LABEL,
                        call.argument<String>("exitLabel"),
                    )
                    putExtra(
                        TransferService.EXTRA_EXIT_NEEDS_APP,
                        call.argument<Boolean>("exitNeedsApp") ?: false,
                    )
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    startForegroundService(intent)
                } else {
                    startService(intent)
                }
                result.success(true)
            }

            "stop" -> {
                startService(Intent(this, TransferService::class.java).apply {
                    action = TransferService.ACTION_STOP
                })
                result.success(true)
            }

            // finish() alone leaves the task card in Recents, showing a snapshot
            // of an app the user has just closed and offering to resume it. The
            // process stays alive either way, because the engine belongs here
            // and not to the Activity.
            "exitApp" -> {
                val current = activity
                if (current == null) {
                    // Exiting from the notification with no Activity left: the
                    // service is what keeps the process alive, but the task
                    // card is still in Recents and has to go with the app.
                    result.success(removeOwnTasks())
                } else {
                    current.finishAndRemoveTask()
                    result.success(true)
                }
            }

            "takeServiceTimeout" -> result.success(takeServiceTimeout())

            // Answers whether the picker opened, not what was picked: the
            // Activity showing it may be destroyed and re-created before the
            // user has chosen, so the choice comes back later through
            // deliverPickedFiles instead of as this call's result.
            "pickFiles" -> result.success(activity?.pickFiles() ?: false)

            // The About screen, drawn by the shared module rather than in Dart:
            // one dialog for every project here. Dart hands over the facts only
            // it knows — the build date and the rows below it, labels already
            // translated — and the module reads the rest off the package.
            "showAbout" -> result.success(
                activity?.showAbout(
                    call.argument<String>("buildDate").orEmpty(),
                    call.argument<List<List<String>>>("extra") ?: emptyList(),
                ) ?: false,
            )

            // The palette's accent, for the shared About and update dialogs, which
            // read it when they open. Process-wide like the engine: the update
            // dialog can come up before Dart has drawn anything, and is then in
            // the module's own blue-grey. Dart's ARGB arrives as a Long once it is
            // past Int.MAX_VALUE, so it is taken as a Number.
            "dialogAccent" -> {
                About.accent = call.argument<Number>("accent")?.toLong()?.toInt()
                result.success(true)
            }

            // The installed package itself, so a phone that has no EasySend can
            // be handed one over HTTP. Readable by its own app, whatever the
            // storage permissions are.
            "apkPath" -> result.success(applicationInfo.sourceDir)

            // Free bytes on the volume holding the given folder, as this app
            // may use them.
            "freeBytes" -> result.success(
                StatFs(call.argument<String>("path").orEmpty()).availableBytes,
            )

            "openFile" -> result.success(
                activity?.openFile(call.argument<String>("path")) ?: false,
            )

            "openFolder" -> result.success(
                activity?.openFolder(call.argument<String>("path")) ?: false,
            )

            "scanMedia" -> {
                scanMedia(call.argument<List<String>>("paths") ?: emptyList())
                result.success(true)
            }

            "acquireMulticast" -> {
                acquireMulticast()
                result.success(true)
            }

            "releaseMulticast" -> {
                releaseMulticast()
                result.success(true)
            }

            else -> result.notImplemented()
        }
    }

    /**
     * Registers received pictures and videos with the media store, so a gallery
     * shows them.
     *
     * Nothing is copied and nothing moves: the files stay in the receive folder
     * and the scan only tells MediaStore that they are there. Written through
     * the File API, they leave the index unaware of them, which is why a
     * received photo is otherwise reachable from a file manager alone.
     *
     * The application context on purpose. A transfer can finish with no
     * Activity alive at all — that is what background receiving is for — and a
     * scan that needed a screen would be skipped in exactly the case the files
     * arrived unwatched.
     */
    private fun scanMedia(paths: List<String>) {
        if (paths.isEmpty()) return
        // The types are left to the scanner: it reads them off the extension,
        // which is all this side knows about the file anyway.
        MediaScannerConnection.scanFile(this, paths.toTypedArray(), null, null)
    }

    /**
     * Hands the picked paths to Dart, empty list for a cancelled pick.
     *
     * Sent from here rather than from the Activity because the Activity that
     * receives the result may be a different instance from the one that opened
     * the picker, while this channel and its engine belong to the process.
     */
    fun deliverPickedFiles(paths: List<String>) {
        serviceChannel.invokeMethod("filesPicked", paths)
    }

    /**
     * A press on the ongoing notification, handed to Dart to act on.
     *
     * No Activity is needed: this channel and its engine belong to the process,
     * which is what the foreground service is keeping alive.
     */
    fun notifyDart(method: String) {
        serviceChannel.invokeMethod(method, null)
    }

    // Only this app's own tasks are reachable, which is exactly what is wanted:
    // one entry belonging to a screen that no longer exists.
    private fun removeOwnTasks(): Boolean {
        val manager = getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
            ?: return false
        var removed = false
        for (task in manager.appTasks) {
            task.finishAndRemoveTask()
            removed = true
        }
        return removed
    }

    fun reportServiceTimeout(fgsType: Int) {
        getSharedPreferences(SERVICE_PREFS, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(SERVICE_TIMED_OUT, true)
            .apply()
        serviceChannel.invokeMethod(
            "serviceTimeout",
            fgsType,
            object : MethodChannel.Result {
                override fun success(result: Any?) = clearServiceTimeout()
                override fun error(code: String, message: String?, details: Any?) = Unit
                override fun notImplemented() = Unit
            },
        )
    }

    fun takeServiceTimeout(): Boolean {
        val prefs = getSharedPreferences(SERVICE_PREFS, Context.MODE_PRIVATE)
        val timedOut = prefs.getBoolean(SERVICE_TIMED_OUT, false)
        if (timedOut) clearServiceTimeout()
        return timedOut
    }

    private fun clearServiceTimeout() {
        getSharedPreferences(SERVICE_PREFS, Context.MODE_PRIVATE)
            .edit()
            .remove(SERVICE_TIMED_OUT)
            .apply()
    }

    fun acquireMulticast() {
        if (multicastLock?.isHeld == true) return
        val wifi = getSystemService(Context.WIFI_SERVICE) as WifiManager
        multicastLock = wifi.createMulticastLock("EasySend::discovery").apply {
            setReferenceCounted(false)
            acquire()
        }
    }

    fun releaseMulticast() {
        multicastLock?.let { if (it.isHeld) it.release() }
        multicastLock = null
    }
}
