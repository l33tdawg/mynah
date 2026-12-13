package main

import (
	"github.com/l33tdawg/mynah/webrtc/internal/callaudio"
	"github.com/l33tdawg/mynah/webrtc/internal/speech"
	"net"
	"slices"
	"testing"
	"time"
)

func TestCutInPausesTheCurrentSentenceAndDropsLateAudio(t *testing.T) {
	c := &conversation{}
	c.enqueue([]int16{1, 2, 3, 4, 5, 6})
	if !slices.Equal(c.nextFrame(2), []int16{1, 2}) {
		t.Fatal("opening frame")
	}
	c.yielding = true
	if c.nextFrame(2) != nil {
		t.Fatal("talked over a possible interruption")
	}
	c.yielding = false
	c.capturing = true
	c.enqueue([]int16{7, 8})
	if c.nextFrame(2) != nil {
		t.Fatal("talked over caller")
	}
	c.capturing = false
	c.awaiting = 1
	if c.nextFrame(2) != nil {
		t.Fatal("talked during recognition")
	}
	c.resolveSpeech(false)
	if !slices.Equal(c.nextFrame(2), []int16{3, 4}) {
		t.Fatal("lost the rest after a cough")
	}
	c.awaiting = 2
	c.resolveSpeech(true)
	c.enqueue([]int16{9, 10})
	if c.nextFrame(2) != nil {
		t.Fatal("second interruption was ignored")
	}
	c.resolveSpeech(false)
	if !slices.Equal(c.nextFrame(2), []int16{9, 10}) {
		t.Fatal("heard stale speech after correction")
	}
}

func TestCallerStopsSendingPacketsAtEndOfQuestion(t *testing.T) {
	endpoint, agent := net.Pipe()
	defer endpoint.Close()
	defer agent.Close()
	c := newConversation(endpoint, "", nil, speech.DefaultSettings(), nil)
	frames := make(chan []int16, 50)
	defer close(frames)
	go c.listenFrames(frames)
	voiced := make([]int16, speech.FrameSamples)
	for i := range voiced {
		voiced[i] = 1800
	}
	for turn := 0; turn < 2; turn++ {
		for i := 0; i < 40; i++ {
			frames <- voiced
		}
		agent.SetReadDeadline(time.Now().Add(2 * time.Second))
		kind, wav, err := callaudio.ReadFrame(agent)
		if err != nil || kind != callaudio.KindLiveSpeech || len(wav) < 24000 {
			t.Fatalf("turn %d did not reach recognition: %v, %d bytes", turn, err, len(wav))
		}
		c.resolveSpeech(false)
	}
}
