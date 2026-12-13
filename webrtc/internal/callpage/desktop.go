package callpage

import (
	_ "embed"
	"strings"
)

//go:embed desktop.html
var desktop string

// RenderDesktop shares the phone client's negotiation and echo cancellation.
// The Mac view owns hangup and supplies recognition and generation milestones.
func RenderDesktop(ice, offer, report string) string {
	_, client, ok := strings.Cut(Render(ice, offer, report), "<script>")
	if !ok {
		panic("missing call client")
	}
	return desktop + "<script>" + client
}
