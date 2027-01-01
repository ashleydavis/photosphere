import React, { useEffect, useState } from "react";
import { log } from "utils";
import { Route, Routes, Navigate, useNavigate, useLocation } from "react-router-dom";
import { GalleryPage } from "./pages/gallery/gallery";
import { usePlatform } from "./context/platform-context";
import { useIsMobile, MOBILE_BREAKPOINT_PX } from "./lib/use-is-mobile";
import { useAssetDatabase } from "./context/asset-database-source";
import { FullscreenSpinner } from "./components/full-screen-spinnner";
import { useColorScheme } from "@mui/material/styles";
import Drawer from "@mui/material/Drawer";
import { PhotosphereThemeProvider } from "./components/photosphere-theme-provider";
import { LeftSidebar } from "./components/left-sidebar";
import { RightSidebar } from "./components/right-sidebar";
import { JobsDialog } from "./components/jobs-dialog";
import { DatabaseSummaryDialog } from "./components/database-summary-dialog";
import { Navbar } from "./components/navbar";
import { MobileTabBar } from "./components/mobile-tab-bar";
import { Fps } from "./components/fps";
import { AboutPage } from "./pages/about";
import { DeveloperPage } from "./pages/developer";
import { NewsPage } from "./pages/news";
import { MapPage } from "./pages/map/map-page";
import { ConfigurationDialog } from "./components/configuration-dialog";
import { useToast } from "./context/toast-context";
import { ToastContainer } from "./components/toast-container";
import { useImport } from "./context/import-context";
import { ImportPage } from "./pages/import/import-page";
import { DatabasesPage } from "./pages/databases/databases-page";
import { DatabaseSummaryPage } from "./pages/database-summary";
import { SecretsPage } from "./pages/secrets/secrets-page";
import { OpenDatabaseModal } from "./components/open-database-modal";
import { CreateDatabaseModal } from "./components/create-database-modal";
import { AddDatabaseModal } from "./components/add-database-modal";
import { openBugReport } from "./lib/bug-report";
import { useThemeSetting } from "./lib/use-theme-setting";

//
// The main page of the Photosphere app.
//
function __Main() {
    const {
        isWorking,
        databasePath,
        openDatabase,
    } = useAssetDatabase();

    //
    // Whether the mobile (compact) layout is active, derived from the viewport
    // width and updated live as the window is resized or a device rotates. This
    // drives only layout/CSS; platform and native behaviour are unaffected.
    //
    const isMobile = useIsMobile();

    //
    // Set to true to open the left sidebar.
    //
    const [sidebarOpen, setSidebarOpen] = useState<boolean>(false);

    //
    // Set to true to open the right sidebar.
    //
    const [rightSidebarOpen, setRightSidebarOpen] = useState<boolean>(false);

    //
    // Set to true to show the background jobs, opened from the navbar spinner.
    //
    const [jobsDialogOpen, setJobsDialogOpen] = useState<boolean>(false);

    //
    // Set to true to show the database summary, opened from the navbar's photo count.
    //
    const [databaseSummaryDialogOpen, setDatabaseSummaryDialogOpen] = useState<boolean>(false);

    //
    // Set to true to open the configuration dialog.
    //
    const [configurationOpen, setConfigurationOpen] = useState<boolean>(false);

    //
    // Set to true to open the "open database" modal.
    //
    const [openDatabaseModalOpen, setOpenDatabaseModalOpen] = useState<boolean>(false);

    //
    // Set to true to open the "create database" modal.
    //
    const [createDatabaseModalOpen, setCreateDatabaseModalOpen] = useState<boolean>(false);

    //
    // Set to true to open the "add database" modal.
    //
    const [addDatabaseModalOpen, setAddDatabaseModalOpen] = useState<boolean>(false);

    const platform = usePlatform();

    //
    // The open route, whose first part keys the page area below.
    //
    const location = useLocation();

    const { setMode } = useColorScheme();
    const [themeSetting] = useThemeSetting();
    const [systemTheme, setSystemTheme] = useState<"light" | "dark">("light");

    //
    // The operating system's theme, which the system setting resolves to, re-read whenever the web view reports the scheme changed.
    //
    useEffect(() => {
        const mediaTheme = window.matchMedia("(prefers-color-scheme: dark)");
        const readSystemTheme = (): void => {
            platform.getSystemTheme().then(setSystemTheme).catch((error: Error) => {
                console.error(`Could not read the system theme: ${error.message}`);
            });
        };
        readSystemTheme();
        mediaTheme.addEventListener("change", readSystemTheme);
        const unsubscribe = platform.onConfigChanged(event => {
            if (event.path === "theme") {
                readSystemTheme();
            }
        });
        return () => {
            mediaTheme.removeEventListener("change", readSystemTheme);
            unsubscribe();
        };
    }, [platform]);

    //
    // MUI follows the theme setting: "system" uses the operating system's theme, and a light or dark setting is applied directly.
    //
    useEffect(() => {
        setMode(themeSetting === "system" ? systemTheme : themeSetting);
    }, [themeSetting, systemTheme, setMode]);

    const { addToast } = useToast();
    const navigate = useNavigate();
    const { status: importStatus, importItems, startImportDirectories } = useImport();

    //
    // Show a completion toast when an import finishes, with a "View photo" action button
    // that opens the first imported photo in the gallery.
    //
    useEffect(() => { //todo: This seems bad. Feel like there must be a better way to route notifications to the frontend.
        if (importStatus === 'completed') {
            const successItems = importItems.filter(item => item.status === 'success');
            const successCount = successItems.length;
            log.event(`${successCount} assets imported`);

            // Open the first successfully imported photo in the gallery; omit the action when nothing was added.
            const firstImportedAssetId = successItems.length > 0 ? successItems[0].assetId : undefined;
            addToast({
                message: `Import complete: ${successCount} asset${successCount !== 1 ? 's' : ''} added`,
                color: 'success',
                duration: 0,
                action: firstImportedAssetId
                    ? {
                        label: 'View photo',
                        onClick: () => navigate(`/gallery/${firstImportedAssetId}`),
                    }
                    : undefined,
            });
        }
        else if (importStatus === 'failed') {
            addToast({
                message: "The import failed. Some photos are not in the database. Import them again.",
                color: 'danger',
                duration: 0,
            });
        }
    // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [importStatus]);

    //
    // Subscribe to show-notification events from the main process and display toasts.
    //
    useEffect(() => {
        const unsubscribe = platform.onShowNotification((data) => {
            let action;
            if (data.action) {
                const urlAction = data.action;
                action = { label: urlAction.label, onClick: () => window.open(urlAction.url, '_blank', 'noopener') };
            }
            else if (data.folderPath) {
                const folderPath = data.folderPath;
                action = { label: 'Open Folder', onClick: () => platform.openFolder(folderPath) };
            }
            else {
                action = undefined;
            }

            // News toasts carry a newsId so we can persist "seen" state in the config file
            // only when the user clicks the close button (via markNewsAsShown). Other
            // toasts (sync results, generic notifications) have no newsId and need no
            // dismissal callback.
            let onDismiss: (() => void) | undefined = undefined;
            if (data.newsId) {
                const newsId = data.newsId;
                onDismiss = () => {
                    platform.markNewsAsShown(newsId);
                };
            }

            addToast({
                message: data.message,
                color: data.color,
                duration: data.duration,
                link: data.link,
                action,
                onDismiss,
            });
        });
        return unsubscribe;
    }, [platform, addToast]);

    //
    // Open the right sidebar when the navbar's job indicator is clicked, which is where the jobs are
    // listed and cancelled. A window event rather than a prop, so the indicator can sit anywhere in
    // the navbar without the sidebar's open state being threaded down to it.
    //
    useEffect(() => {
        const showJobs = () => setJobsDialogOpen(true);
        window.addEventListener("photosphere:show-jobs", showJobs);
        return () => {
            window.removeEventListener("photosphere:show-jobs", showJobs);
        };
    }, []);

    //
    // Open the database summary when the navbar's photo count is clicked, which is where the number
    // it shows comes from. A window event for the same reason as the jobs listener above it.
    //
    useEffect(() => {
        const showDatabaseSummary = () => setDatabaseSummaryDialogOpen(true);
        window.addEventListener("photosphere:show-database-summary", showDatabaseSummary);
        return () => {
            window.removeEventListener("photosphere:show-database-summary", showDatabaseSummary);
        };
    }, []);

    //
    // Opens the Open Database dialog when the Ziggy action open-database runs, from the File menu, its shortcut or the sidebar's item.
    //
    useEffect(() => {
        return platform.registerAction("open-database", () => setOpenDatabaseModalOpen(true));
    }, [platform]);

    //
    // Opens another window of the app when the Ziggy action new-window runs, from the File menu or its shortcut.
    //
    useEffect(() => {
        return platform.registerAction("new-window", () => {
            platform.newWindow().catch((error: Error) => {
                console.error(`The new window did not open: ${error.message}`);
            });
        });
    }, [platform]);

    //
    // Listen to the host: menu actions it dispatches by name, and messages from the tasks it runs.
    //
    // A task message is how a task reaches the interface on every platform, the Electron main process
    // forwarding it to the renderer and the native plugin emitting it to the WebView, so a task that
    // has made a database the user asked for says so here and this is the one place that opens it.
    // A database the user already has open is left alone: taking them out of what they are looking at
    // is worse than not opening anything, and nothing is lost, since the new database is in the list
    // and is recorded as the one media import writes to.
    //
    useEffect(() => {
        const unsubscribeTaskMessage = platform.onTaskMessage((_taskId, message) => {
            if (message.type !== "database-opened" || databasePath) {
                return;
            }

            openDatabase(message.databasePath as string)
                .catch(error => log.exception("Failed to open the database a background task made", error as Error));
        });

        const unsubscribePlatformEvent = platform.onPlatformEvent((event) => {
            if (event.type !== 'menu-action') {
                return;
            }
            switch (event.action) {
                case 'open-configuration':
                    setConfigurationOpen(true);
                    break;

                case 'new-database':
                    setCreateDatabaseModalOpen(true);
                    break;

                case 'add-database':
                    setAddDatabaseModalOpen(true);
                    break;

                case 'import-assets':
                    startImportDirectories().catch(error => {
                        log.exception('Error starting import from menu', error as Error);
                        addToast({
                            message: `Failed to start import: ${(error as Error).message}`,
                            color: 'danger',
                            duration: 8000,
                        });
                    });
                    break;

                case 'report-bug':
                    openBugReport();
                    break;
            }
        });

        return () => {
            unsubscribeTaskMessage();
            unsubscribePlatformEvent();
        };
    }, [platform, databasePath, openDatabase, startImportDirectories, addToast, navigate]);

    //
    // Adds the mobile or desktop class to the body based on the current form
    // factor, re-running whenever the viewport crosses the mobile breakpoint.
    //
    useEffect(() => {
        const formFactor = isMobile ? 'mobile' : 'desktop';
        document.body.classList.remove('mobile', 'desktop');
        document.body.classList.add(formFactor);
        log.info(`Form factor: ${formFactor} (viewport width ${window.innerWidth}px, breakpoint ${MOBILE_BREAKPOINT_PX}px)`);

        // Cleanup: remove class on unmount
        return () => {
            document.body.classList.remove('mobile', 'desktop');
        };
    }, [isMobile]);

    //
    // Auto-open last database when no database is loaded (only once on initial mount).
    //
    useEffect(() => {
        async function autoOpenLastDatabase() {
            // Only auto-open if no database is currently loaded
            if (databasePath) {
                return;
            }

            try {
                const lastDatabase = await platform.getLastDatabase();
                if (lastDatabase) {
                    await openDatabase(lastDatabase);
                }
            }
            catch (error) {
                log.exception("Error auto-opening last database:", error as Error);
            }
        }

        autoOpenLastDatabase();
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, []); // Only run once on mount

    //
    // The first part of the route, which keys the page area so the page moves in when another
    // page opens, but not when the same page opens another photo.
    //
    const pageKey = location.pathname.split("/")[1];

    return (
        <>
            {/* The frame: the navbar across the top, the page under it and, on a mobile, the tab
                bar at the foot of the screen with the page buttons. */}
            <div className="flex flex-col h-full">
                <Navbar
                    sidebarOpen={sidebarOpen}
                    setSidebarOpen={setSidebarOpen}
                    setRightSidebarOpen={setRightSidebarOpen}
                    onOpenConfiguration={() => setConfigurationOpen(true)}
                />

                <div
                    id="main"
                    className="select-none flex-1"
                    style={{
                        backgroundColor: "var(--color-bg)",
                        color: "var(--color-text)",
                    }}
                    >
                    <div
                        id="content"
                        key={pageKey}
                        className="photosphere-page-change"
                        >
                        <Routes>
                            {/* TODO: Move to a DatabaseView component. */}
                            <Route
                                path="/gallery/:assetId?"
                                element={
                                    <GalleryPage
                                        />
                                }
                                />

                            <Route
                                path="/map/:assetId?"
                                element={<MapPage />}
                                />

                            <Route
                                path="/about"
                                element={<AboutPage />}
                                />

                            <Route
                                path="/developer"
                                element={<DeveloperPage />}
                                />

                            <Route
                                path="/news"
                                element={<NewsPage />}
                                />

                            <Route
                                path="/import"
                                element={<ImportPage />}
                                />

                            <Route
                                path="/database-summary"
                                element={<DatabaseSummaryPage />}
                                />

                            <Route
                                path="/databases"
                                element={<DatabasesPage />}
                                />

                            <Route
                                path="/secrets"
                                element={<SecretsPage />}
                                />

                            <Route
                                path="/"
                                element={
                                    <Navigate
                                        replace
                                        to="/gallery"
                                        />
                                }
                                />

                        </Routes>
                    </div>
                </div>

                {isMobile && <MobileTabBar />}
            </div>

            <Drawer
                open={sidebarOpen}
                onClose={() => setSidebarOpen(false)}
                slotProps={{
                    paper: {
                        sx: {
                            width: isMobile ? "85%" : "calc(var(--space-8) * 9)",
                        },
                    },
                }}
                >
                <LeftSidebar
                    sidebarOpen={sidebarOpen}
                    setSidebarOpen={setSidebarOpen}
                    onOpenConfiguration={() => setConfigurationOpen(true)}
                    onNewDatabase={() => setCreateDatabaseModalOpen(true)}
                    onAddDatabase={() => setAddDatabaseModalOpen(true)}
                    />
            </Drawer>

            <Drawer
                anchor="right"
                open={rightSidebarOpen}
                onClose={() => setRightSidebarOpen(false)}
                slotProps={{
                    paper: {
                        sx: {
                            width: isMobile ? "85%" : "calc(var(--space-8) * 10)",
                            borderRight: "none",
                            borderLeft: "1px solid var(--color-border)",
                        },
                    },
                }}
                >
                <RightSidebar
                    sidebarOpen={rightSidebarOpen}
                    setSidebarOpen={setRightSidebarOpen}
                    />
            </Drawer>

            <JobsDialog
                open={jobsDialogOpen}
                onClose={() => setJobsDialogOpen(false)}
                />

            <DatabaseSummaryDialog
                open={databaseSummaryDialogOpen}
                onClose={() => setDatabaseSummaryDialogOpen(false)}
                />


            <ConfigurationDialog
                open={configurationOpen}
                onClose={() => setConfigurationOpen(false)}
                />

            <OpenDatabaseModal
                open={openDatabaseModalOpen}
                onClose={() => setOpenDatabaseModalOpen(false)}
                />

            <CreateDatabaseModal
                open={createDatabaseModalOpen}
                onClose={() => setCreateDatabaseModalOpen(false)}
                />

            <AddDatabaseModal
                open={addDatabaseModalOpen}
                onClose={() => setAddDatabaseModalOpen(false)}
                />

            {isWorking
                && <FullscreenSpinner />
            }

            <Fps />

            <ToastContainer />
        </>
    );
}

//
// Wrapped/exported version of Main that ties in the MUI theme.
//
export function Main() {
    return (
        <PhotosphereThemeProvider>
            <__Main />
        </PhotosphereThemeProvider>
    );
}
