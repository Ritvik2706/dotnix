package main

// Catching up on demand, and after the laptop wakes.
//
// A connection can die without a word: after a suspend the socket is gone
// but no Disconnected event comes, so whatsmeow's auto-reconnect never
// starts and the chats stop moving (seen 2026-11-16: no socket at all, the
// newest message hours old). `resync` drops whatever is left of the
// connection, connects again (WhatsApp then hands over what was missed, as
// an offline sync), fetches the app state again (names, mutes, pins,
// archived) and sends the chats. The island shows it as its usual
// "Updating… → Up to date" and reloads the open chat.
//
// Asked for by the island ({"op": "sync"}: R or :sync in the view) and done
// by itself when logind says the machine woke up (PrepareForSleep false),
// watched with `gdbus monitor`: an event, no polling.

import (
	"context"
	"fmt"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"go.mau.fi/whatsmeow/appstate"
)

var (
	resyncMu   sync.Mutex
	connecting atomic.Bool // connect() is trying (main.go)
)

// watchConnection: a linked helper with no connection for a minute (looks every 10 s, so
// whatsmeow's own quick reconnect is let be) reconnects and catches up. Covers what no event
// says: the Wi-Fi changing, a socket gone quiet. It also sees the laptop wake: the wall clock
// jumps ahead of the monotonic one across a suspend (Go's monotonic clock stops while asleep),
// so no process has to listen to logind for it.
func watchConnection() {
	down := 0
	for {
		before := time.Now()
		time.Sleep(10 * time.Second)
		if wall := time.Now().Round(0).Sub(before.Round(0)); wall > 25*time.Second {
			// Asleep for a while: give the network a moment to come back (connect() retries anyway).
			go func() {
				time.Sleep(3 * time.Second)
				resync("woke up")
			}()
			down = 0
			continue
		}
		if cli == nil || cli.Store.ID == nil || connecting.Load() || cli.IsConnected() {
			down = 0
			continue
		}
		if down++; down >= 6 {
			down = 0
			resync("no connection for a minute")
		}
	}
}

func resync(why string) {
	if !resyncMu.TryLock() {
		return // one at a time; a second ask while it runs is the same ask
	}
	defer resyncMu.Unlock()
	if cli == nil || cli.Store.ID == nil {
		return // not linked: nothing to catch up on
	}
	fmt.Fprintln(os.Stderr, "lumen-wa resync:", why)
	emit(map[string]any{"t": "sync", "on": true, "done": 0, "total": 10})

	cli.Disconnect()
	// A few tries (~12 s), not forever: with no network the island would say "Syncing…" for
	// good and every later ask would be swallowed by the lock. It says offline instead, and
	// connect() keeps trying in the background (the watchdog resyncs once it is back).
	up := false
	for i := 0; i < 4 && !up; i++ {
		if i > 0 {
			time.Sleep(time.Duration(2*i) * time.Second)
		}
		err := cli.Connect()
		up = err == nil || cli.IsConnected()
		if !up {
			fmt.Fprintln(os.Stderr, "lumen-wa resync connect:", err)
		}
	}
	if !up {
		emit(map[string]any{"t": "sync", "on": false, "done": 0, "total": 10})
		state("offline", "Can't reach WhatsApp, trying again…")
		go connect()
		return
	}
	for i := 0; i < 150 && !cli.IsLoggedIn(); i++ {
		time.Sleep(100 * time.Millisecond)
	}
	if !cli.IsLoggedIn() {
		emit(map[string]any{"t": "sync", "on": false, "done": 0, "total": 10})
		state("offline", "Can't reach WhatsApp, trying again…")
		return
	}
	emit(map[string]any{"t": "sync", "on": true, "done": 4, "total": 10})

	for i, name := range appstate.AllPatchNames {
		// Each with a time limit (a half-dead socket must not hold the sync), and once more
		// after a moment if the session store was busy (an offline sync writing to it).
		for try := 0; try < 2; try++ {
			c, cancel := context.WithTimeout(ctx, 20*time.Second)
			err := cli.FetchAppState(c, name, false, false)
			cancel()
			if err == nil {
				break
			}
			fmt.Fprintln(os.Stderr, "lumen-wa appstate:", name, err)
			if !strings.Contains(err.Error(), "locked") {
				break
			}
			time.Sleep(time.Second)
		}
		emit(map[string]any{"t": "sync", "on": true, "done": 5 + i, "total": 10})
	}
	lastChats = ""
	sendChats()
	// An offline sync WhatsApp started on reconnecting ends itself (endSync);
	// otherwise this is the end.
	if !syncing.Load() {
		emit(map[string]any{"t": "sync", "on": false, "done": 10, "total": 10})
	}
}

