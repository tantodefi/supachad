// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"testing"

	"github.com/ProtonMail/go-proton-api"
)

func events(from, count int) []proton.CalendarEvent {
	out := make([]proton.CalendarEvent, count)
	for i := range out {
		out[i].ID = fmt.Sprint(from + i)
	}
	return out
}

func TestResumedSessionKeepsTheSaltsFromLogin(t *testing.T) {
	sessionFile = filepath.Join(t.TempDir(), "session.json")
	salts := proton.Salts{{ID: "key-1", KeySalt: "c2FsdA=="}}
	saveSession(proton.Auth{UID: "u", RefreshToken: "r1"}, salts)
	first, err := loadSession()
	if err != nil {
		t.Fatal(err)
	}
	saveSession(proton.Auth{UID: "u", RefreshToken: "r2"}, first.Salts)
	second, err := loadSession()
	if err != nil {
		t.Fatal(err)
	}
	if second.RefreshToken != "r2" || len(second.Salts) != 1 || second.Salts[0] != salts[0] {
		t.Fatal("the refreshed session lost its salts")
	}
	info, err := os.Stat(sessionFile)
	if err != nil || info.Mode().Perm() != 0600 {
		t.Fatalf("session file must be private: %v %v", info.Mode(), err)
	}
}

func TestSessionFromAnOlderBuildStillLoads(t *testing.T) {
	sessionFile = filepath.Join(t.TempDir(), "session.json")
	saveSession(proton.Auth{UID: "u", RefreshToken: "r"}, nil)
	session, err := loadSession()
	if err != nil || len(session.Salts) != 0 {
		t.Fatalf("got %v, %v", session, err)
	}
}

func TestEventsAreCollectedOncePerRange(t *testing.T) {
	asked := []string{}
	got, err := collectCalendarEvents(url.Values{"Start": {"1"}, "End": {"2"}}, func(page int, q url.Values) ([]proton.CalendarEvent, error) {
		asked = append(asked, q.Get("Type")+"/"+fmt.Sprint(page))
		if q.Get("Start") != "1" || q.Get("End") != "2" || q.Get("Timezone") != "UTC" {
			t.Fatalf("range not sent: %v", q)
		}
		switch q.Get("Type") + fmt.Sprint(page) {
		case "00":
			return events(0, calendarEventPageSize), nil
		case "01":
			return events(100, 5), nil
		case "10":
			return events(100, 6), nil // five repeats, one new
		}
		return nil, nil
	})
	if err != nil || len(got) != 106 {
		t.Fatalf("got %d events, %v", len(got), err)
	}
	if fmt.Sprint(asked) != "[0/0 0/1 1/0 2/0 3/0]" {
		t.Fatalf("asked %v", asked)
	}
}

func TestPagingStopsWhenTheServerRepeatsAPage(t *testing.T) {
	calls := 0
	got, err := collectCalendarEvents(nil, func(int, url.Values) ([]proton.CalendarEvent, error) {
		calls++
		return events(0, calendarEventPageSize), nil
	})
	if err != nil || len(got) != calendarEventPageSize || calls != 5 {
		t.Fatalf("got %d events in %d calls, %v", len(got), calls, err)
	}
}

func TestEventErrorsAreReturned(t *testing.T) {
	want := errors.New("down")
	if _, err := collectCalendarEvents(nil, func(int, url.Values) ([]proton.CalendarEvent, error) { return nil, want }); !errors.Is(err, want) {
		t.Fatal(err)
	}
}
