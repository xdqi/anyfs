import { _electron, type ElectronApplication } from '@playwright/test';
import { execFileSync } from 'node:child_process';
import { basename } from 'node:path';

// Launch a packaged app for Playwright. Playwright only injects its
// `-r loader.js` startup gate when launching unpackaged Electron binaries, so
// without `ANYFS_E2E_WAIT_PLAYWRIGHT=1` the packaged app opens its COOP/COEP
// window before `Target.setAutoAttach` is active and can race `Page.getFrameTree`
// (dropping `Page.frameNavigated` and hanging `electron.launch()`). That gate
// is mirrored in `electron-demo/src/main.ts`. This wrapper also bounds the
// launch timeout, prints running processes on failure, and kills any stray app.
export async function launchPackaged(
    exe: string,
    env: Record<string, string>,
    timeout = 120_000,
): Promise<ElectronApplication> {
    try {
        return await _electron.launch({
            executablePath: exe,
            args: process.platform === 'linux' ? ['--no-sandbox'] : [],
            env: { ...env, ANYFS_E2E_WAIT_PLAYWRIGHT: '1' },
            timeout,
        });
    } catch (e) {
        const first = (e instanceof Error ? e.message : String(e)).split('\n')[0];
        console.warn(`[launchPackaged] ${first}`);
        killStray(exe);
        throw e;
    }
}

function killStray(exe: string): void {
    try {
        const list =
            process.platform === 'win32'
                ? execFileSync('tasklist', ['/v', '/fi', `IMAGENAME eq ${basename(exe)}`], {
                      encoding: 'utf8',
                  })
                : execFileSync('ps', ['axo', 'pid,ppid,etime,stat,command'], { encoding: 'utf8' })
                      .split('\n')
                      .filter((l) => l.includes(basename(exe)))
                      .join('\n');
        console.warn(`[launchPackaged] processes before cleanup:\n${list}`);
    } catch {
        // listing is best effort
    }
    try {
        if (process.platform === 'win32') {
            execFileSync('taskkill', ['/F', '/T', '/IM', basename(exe)], { stdio: 'ignore' });
        } else {
            execFileSync('pkill', ['-x', basename(exe)], { stdio: 'ignore' });
        }
    } catch {
        // nothing left to kill
    }
}
