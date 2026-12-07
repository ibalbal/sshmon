package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"path/filepath"
	"strconv"
	"strings"

	"sshmon/mesh/diff"
	"sshmon/mesh/proto"
)

func resolveDiffStorePath(flagPath string, deps cliDeps) (string, error) {
	if p := strings.TrimSpace(flagPath); p != "" {
		return p, nil
	}
	if p := strings.TrimSpace(deps.getenv(envDiffStoreFile)); p != "" {
		return p, nil
	}
	base, err := deps.userConfigDir()
	if err != nil {
		return "", fmt.Errorf("resolve user config dir: %w", err)
	}
	return filepath.Join(base, proto.BrandSlug, "diff-comments.json"), nil
}

func doControlJSONRequest(
	ctx context.Context,
	g globalOpts,
	deps cliDeps,
	method string,
	endpointPath string,
	query url.Values,
	reqBody any,
) ([]byte, bool, error) {
	return doControlJSONRequestWithLimit(ctx, g, deps, method, endpointPath, query, reqBody, maxControlRespSize)
}

func doControlJSONRequestWithLimit(
	ctx context.Context,
	g globalOpts,
	deps cliDeps,
	method string,
	endpointPath string,
	query url.Values,
	reqBody any,
	maxRespBytes int64,
) ([]byte, bool, error) {
	if maxRespBytes <= 0 {
		maxRespBytes = maxControlRespSize
	}
	urlStr := strings.TrimSpace(g.controlURL)
	sockPath := strings.TrimSpace(g.controlSock)
	if urlStr == "" && sockPath == "" {
		return nil, false, nil
	}

	var client *http.Client
	var targetURL string
	if urlStr != "" {
		u, err := validateLoopbackControlURL(urlStr)
		if err != nil {
			return nil, true, err
		}
		u.Path = endpointPath
		u.RawPath = ""
		u.RawQuery = query.Encode()
		u.ForceQuery = false
		u.Fragment = ""
		u.RawFragment = ""
		targetURL = u.String()
		if deps.httpClient != nil {
			client = deps.httpClient
		} else {
			client = newLoopbackHTTPClient(defaultHTTPTimeout)
		}
	} else {
		u := url.URL{
			Scheme:   "http",
			Host:     "airtty-control.local",
			Path:     endpointPath,
			RawQuery: query.Encode(),
		}
		targetURL = u.String()
		if deps.httpClient != nil {
			client = deps.httpClient
		} else {
			client = newUnixSocketHTTPClient(sockPath, defaultHTTPTimeout)
		}
	}

	var bodyReader io.Reader
	if reqBody != nil {
		raw, err := json.Marshal(reqBody)
		if err != nil {
			return nil, true, err
		}
		bodyReader = bytes.NewReader(raw)
	}
	req, err := http.NewRequestWithContext(ctx, method, targetURL, bodyReader)
	if err != nil {
		return nil, true, err
	}
	req.Header.Set("Accept", "application/json")
	if reqBody != nil {
		req.Header.Set("Content-Type", "application/json; charset=utf-8")
	}
	if tok := strings.TrimSpace(g.controlToken); tok != "" {
		req.Header.Set(controlTokenHeader, tok)
	}

	resp, err := client.Do(req)
	if err != nil {
		var uerr *url.Error
		if errors.As(err, &uerr) && uerr.Err != nil {
			return nil, true, fmt.Errorf("control request %s failed: %w", endpointPath, uerr.Err)
		}
		return nil, true, fmt.Errorf("control request %s failed: %w", endpointPath, err)
	}
	defer resp.Body.Close()

	respBytes, err := io.ReadAll(io.LimitReader(resp.Body, maxRespBytes+1))
	if err != nil {
		return nil, true, fmt.Errorf("read control response %s: %w", endpointPath, err)
	}
	if int64(len(respBytes)) > maxRespBytes {
		return nil, true, fmt.Errorf("control response %s exceeds %d bytes", endpointPath, maxRespBytes)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, true, fmt.Errorf("control endpoint %s returned HTTP %d: %s", endpointPath, resp.StatusCode, proto.RedactPreview(string(respBytes), 160))
	}
	return respBytes, true, nil
}

func runDiff(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	if len(args) == 0 {
		return writeFailure(deps, g.jsonOut, exitUsage, "missing_subcommand", "usage: airtty diff <summary|comments|reply> [flags]")
	}
	sub := args[0]
	rest := args[1:]
	switch sub {
	case "summary":
		return runDiffSummary(ctx, rest, g, deps)
	case "comments":
		return runDiffComments(ctx, rest, g, deps)
	case "reply":
		return runDiffReply(ctx, rest, g, deps)
	default:
		return writeFailure(deps, g.jsonOut, exitUsage, "unknown_subcommand", fmt.Sprintf("unknown diff subcommand %q (expected summary|comments|reply)", sub))
	}
}

func runDiffSummary(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	fs := flag.NewFlagSet("diff summary", flag.ContinueOnError)
	bindCommonFlags(fs, &g)
	var (
		repoFlag string
		wsID     string
		baseRef  string
		staged   bool
	)
	fs.StringVar(&repoFlag, "repo", "", "repository directory (defaults to cwd)")
	fs.StringVar(&wsID, "ws", strings.TrimSpace(deps.getenv(envWorkspaceID)), "optional workspace id")
	fs.StringVar(&baseRef, "base", "", "optional git base ref (e.g. main, HEAD)")
	fs.BoolVar(&staged, "staged", false, "inspect staged index diff (--cached)")

	if _, err := parseSubFlags("diff summary", args, fs, map[string]bool{
		"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
		"repo": true, "ws": true, "base": true,
	}); err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
	}
	targetNode, err := validateTargetNode(g.targetNode)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_node", err.Error())
	}
	cleanRef, err := diff.ValidateGitRef(baseRef)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_ref", err.Error())
	}
	if strings.TrimSpace(wsID) != "" {
		if wsID, err = diff.ValidateWorkspaceID(wsID); err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_workspace", err.Error())
		}
	}
	repoRoot, err := resolveRepoRoot(repoFlag, deps)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitError, "repo_error", err.Error())
	}

	var sum diff.DiffSummary
	daemonConnected := false
	if strings.TrimSpace(g.controlURL) != "" || strings.TrimSpace(g.controlSock) != "" {
		q := url.Values{}
		q.Set("repo", repoRoot)
		if cleanRef != "" {
			q.Set("base", cleanRef)
		}
		if staged {
			q.Set("staged", strconv.FormatBool(staged))
		}
		raw, used, reqErr := doControlJSONRequest(ctx, g, deps, http.MethodGet, "/v1/diff/summary", q, nil)
		if reqErr != nil {
			return writeFailureSecret(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", reqErr.Error(), g.controlToken)
		}
		daemonConnected = used
		if err := json.Unmarshal(raw, &sum); err != nil {
			return writeFailure(deps, g.jsonOut, exitUnavailable, "invalid_response", fmt.Sprintf("decode diff summary: %v", err))
		}
	} else {
		runner := diff.NewRunner(diff.WithMinInterval(0))
		sum, err = runner.Summary(ctx, repoRoot, cleanRef, staged)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "diff_error", err.Error())
		}
	}

	if sum.Files == nil {
		sum.Files = []diff.DiffFileStat{}
	}
	payload := struct {
		diff.DiffSummary
		WorkspaceID     string `json:"workspaceId,omitempty"`
		TargetNode      string `json:"targetNode"`
		DaemonConnected bool   `json:"daemonConnected"`
	}{
		DiffSummary:     sum,
		WorkspaceID:     wsID,
		TargetNode:      targetNode,
		DaemonConnected: daemonConnected,
	}

	var b strings.Builder
	fmt.Fprintf(&b, "repo=%s branch=%s staged=%t files=%d +%d/-%d truncated=%t\n",
		sum.RepoRoot, sum.Branch, sum.Staged, len(sum.Files), sum.TotalAdditions, sum.TotalDeletions, sum.Truncated)
	for _, f := range sum.Files {
		label := f.Path
		if f.OldPath != "" {
			label = f.OldPath + " -> " + f.Path
		}
		if f.Binary {
			fmt.Fprintf(&b, "  [%s] %s (binary, collapsed=%t)\n", f.Status, label, f.Collapsed)
		} else {
			fmt.Fprintf(&b, "  [%s] %s (+%d/-%d collapsed=%t)\n", f.Status, label, f.Additions, f.Deletions, f.Collapsed)
		}
	}
	return writeSuccess(deps, g.jsonOut, payload, b.String())
}

func runDiffComments(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	fs := flag.NewFlagSet("diff comments", flag.ContinueOnError)
	bindCommonFlags(fs, &g)
	var (
		wsID       string
		filePath   string
		statusFlag string
		storePath  string
		addMode    bool
		lineNum    int
		endLine    int
		sideFlag   string
		anchorText string
		bodyText   string
	)
	fs.StringVar(&wsID, "ws", strings.TrimSpace(deps.getenv(envWorkspaceID)), "workspace id (defaults to AIRTTY_WORKSPACE_ID)")
	fs.StringVar(&filePath, "file", "", "repo-relative file path")
	fs.StringVar(&statusFlag, "status", "all", "filter status (open|sent_to_agent|resolved|all)")
	fs.StringVar(&storePath, "store", "", "local comment store JSON file path")
	fs.BoolVar(&addMode, "add", false, "add a new line-anchored review comment")
	fs.IntVar(&lineNum, "line", 0, "1-based start line (required with --add)")
	fs.IntVar(&endLine, "end-line", 0, "optional 1-based end line (defaults to --line)")
	fs.StringVar(&sideFlag, "side", string(diff.SideNew), "diff side (old|new)")
	fs.StringVar(&anchorText, "anchor", "", "optional code anchor line text")
	fs.StringVar(&bodyText, "body", "", "comment body text (required with --add)")

	if _, err := parseSubFlags("diff comments", args, fs, map[string]bool{
		"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
		"ws": true, "file": true, "status": true, "store": true,
		"line": true, "end-line": true, "side": true, "anchor": true, "body": true,
	}); err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
	}
	targetNode, err := validateTargetNode(g.targetNode)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_node", err.Error())
	}
	cleanWS, err := diff.ValidateWorkspaceID(wsID)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_workspace", "--ws is required: "+err.Error())
	}

	useControl := strings.TrimSpace(storePath) == "" && (strings.TrimSpace(g.controlURL) != "" || strings.TrimSpace(g.controlSock) != "")

	if addMode {
		cleanFile, ferr := diff.ValidateRelPath(filePath)
		if ferr != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_path", ferr.Error())
		}
		if lineNum < 1 {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_line", "--line must be >= 1 when using --add")
		}
		if endLine == 0 {
			endLine = lineNum
		}
		if endLine < lineNum {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_line", "--end-line must be >= --line")
		}
		side := diff.CommentSide(strings.TrimSpace(sideFlag))
		if !side.Valid() {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_side", fmt.Sprintf("invalid --side %q (expected old|new)", sideFlag))
		}
		if strings.TrimSpace(bodyText) == "" {
			return writeFailure(deps, g.jsonOut, exitUsage, "missing_body", "--body is required when using --add")
		}

		var created diff.DiffComment
		if useControl {
			raw, _, reqErr := doControlJSONRequest(ctx, g, deps, http.MethodPost, "/v1/diff/comments", nil, map[string]any{
				"workspaceId": cleanWS,
				"filePath":    cleanFile,
				"side":        side,
				"startLine":   lineNum,
				"endLine":     endLine,
				"anchorText":  anchorText,
				"body":        bodyText,
			})
			if reqErr != nil {
				return writeFailureSecret(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", reqErr.Error(), g.controlToken)
			}
			var resp struct {
				Comment diff.DiffComment `json:"comment"`
			}
			if err := json.Unmarshal(raw, &resp); err != nil {
				return writeFailure(deps, g.jsonOut, exitUnavailable, "invalid_response", fmt.Sprintf("decode added comment: %v", err))
			}
			created = resp.Comment
		} else {
			resolvedStore, serr := resolveDiffStorePath(storePath, deps)
			if serr != nil {
				return writeFailure(deps, g.jsonOut, exitError, "store_error", serr.Error())
			}
			store := diff.NewCommentStore(resolvedStore)
			created, err = store.Add(diff.DiffComment{
				WorkspaceID: cleanWS,
				FilePath:    cleanFile,
				Side:        side,
				StartLine:   lineNum,
				EndLine:     endLine,
				AnchorText:  anchorText,
				Body:        bodyText,
			})
			if err != nil {
				return writeFailure(deps, g.jsonOut, exitError, "comment_error", err.Error())
			}
		}

		payload := map[string]any{
			"workspaceId":     cleanWS,
			"targetNode":      targetNode,
			"daemonConnected": useControl,
			"comment":         created,
		}
		human := fmt.Sprintf("added comment %s on %s:%d-%d (%s)\n", created.ID, created.FilePath, created.StartLine, created.EndLine, created.Side)
		return writeSuccess(deps, g.jsonOut, payload, human)
	}

	cleanFile := ""
	if strings.TrimSpace(filePath) != "" {
		cleanFile, err = diff.ValidateRelPath(filePath)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitUsage, "invalid_path", err.Error())
		}
	}
	cleanStatus := strings.TrimSpace(statusFlag)
	if cleanStatus != "" && cleanStatus != "all" && !diff.CommentStatus(cleanStatus).Valid() {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_status", fmt.Sprintf("invalid --status %q (expected open|sent_to_agent|resolved|all)", statusFlag))
	}

	var comments []diff.DiffComment
	if useControl {
		q := url.Values{}
		q.Set("ws", cleanWS)
		if cleanFile != "" {
			q.Set("file", cleanFile)
		}
		if cleanStatus != "" {
			q.Set("status", cleanStatus)
		}
		raw, _, reqErr := doControlJSONRequest(ctx, g, deps, http.MethodGet, "/v1/diff/comments", q, nil)
		if reqErr != nil {
			return writeFailureSecret(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", reqErr.Error(), g.controlToken)
		}
		var resp struct {
			Comments []diff.DiffComment `json:"comments"`
		}
		if err := json.Unmarshal(raw, &resp); err != nil {
			return writeFailure(deps, g.jsonOut, exitUnavailable, "invalid_response", fmt.Sprintf("decode comments: %v", err))
		}
		comments = resp.Comments
	} else {
		resolvedStore, serr := resolveDiffStorePath(storePath, deps)
		if serr != nil {
			return writeFailure(deps, g.jsonOut, exitError, "store_error", serr.Error())
		}
		store := diff.NewCommentStore(resolvedStore)
		comments, err = store.ListFiltered(cleanWS, cleanFile, cleanStatus)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "comment_error", err.Error())
		}
	}
	if comments == nil {
		comments = []diff.DiffComment{}
	}
	payload := map[string]any{
		"workspaceId":     cleanWS,
		"targetNode":      targetNode,
		"daemonConnected": useControl,
		"count":           len(comments),
		"comments":        comments,
	}
	var b strings.Builder
	fmt.Fprintf(&b, "workspace=%s comments=%d\n", cleanWS, len(comments))
	for _, c := range comments {
		fmt.Fprintf(&b, "  - %s [%s] %s:%d-%d (%s) replies=%d: %s\n",
			c.ID, c.Status, c.FilePath, c.StartLine, c.EndLine, c.Side, len(c.Replies), c.SafeSummary(120))
	}
	return writeSuccess(deps, g.jsonOut, payload, b.String())
}

func runDiffReply(ctx context.Context, args []string, g globalOpts, deps cliDeps) int {
	fs := flag.NewFlagSet("diff reply", flag.ContinueOnError)
	bindCommonFlags(fs, &g)
	var (
		wsID      string
		commentID string
		bodyText  string
		author    string
		resolve   bool
		storePath string
	)
	fs.StringVar(&wsID, "ws", strings.TrimSpace(deps.getenv(envWorkspaceID)), "workspace id (defaults to AIRTTY_WORKSPACE_ID)")
	fs.StringVar(&commentID, "comment", "", "target comment id (required)")
	fs.StringVar(&bodyText, "body", "", "reply body text (required)")
	fs.StringVar(&author, "author", "agent", "reply author (agent|user)")
	fs.BoolVar(&resolve, "resolve", false, "mark the comment thread resolved")
	fs.StringVar(&storePath, "store", "", "local comment store JSON file path")

	if _, err := parseSubFlags("diff reply", args, fs, map[string]bool{
		"on": true, "control-url": true, "control-sock": true, "control-socket": true, "control-token": true,
		"ws": true, "comment": true, "body": true, "author": true, "store": true,
	}); err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_flags", err.Error())
	}
	targetNode, err := validateTargetNode(g.targetNode)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_node", err.Error())
	}
	cleanWS, err := diff.ValidateWorkspaceID(wsID)
	if err != nil {
		return writeFailure(deps, g.jsonOut, exitUsage, "invalid_workspace", "--ws is required: "+err.Error())
	}
	if strings.TrimSpace(commentID) == "" {
		return writeFailure(deps, g.jsonOut, exitUsage, "missing_comment", "--comment is required")
	}
	if strings.TrimSpace(bodyText) == "" {
		return writeFailure(deps, g.jsonOut, exitUsage, "missing_body", "--body is required")
	}

	useControl := strings.TrimSpace(storePath) == "" && (strings.TrimSpace(g.controlURL) != "" || strings.TrimSpace(g.controlSock) != "")
	var (
		updated diff.DiffComment
		reply   diff.DiffReply
	)
	if useControl {
		raw, _, reqErr := doControlJSONRequest(ctx, g, deps, http.MethodPost, "/v1/diff/reply", nil, map[string]any{
			"workspaceId": cleanWS,
			"commentId":   strings.TrimSpace(commentID),
			"author":      strings.TrimSpace(author),
			"body":        bodyText,
			"resolve":     resolve,
		})
		if reqErr != nil {
			return writeFailureSecret(deps, g.jsonOut, exitUnavailable, "daemon_unavailable", reqErr.Error(), g.controlToken)
		}
		var resp struct {
			Comment diff.DiffComment `json:"comment"`
			Reply   diff.DiffReply   `json:"reply"`
		}
		if err := json.Unmarshal(raw, &resp); err != nil {
			return writeFailure(deps, g.jsonOut, exitUnavailable, "invalid_response", fmt.Sprintf("decode reply response: %v", err))
		}
		updated = resp.Comment
		reply = resp.Reply
	} else {
		resolvedStore, serr := resolveDiffStorePath(storePath, deps)
		if serr != nil {
			return writeFailure(deps, g.jsonOut, exitError, "store_error", serr.Error())
		}
		store := diff.NewCommentStore(resolvedStore)
		updated, reply, err = store.AddReply(cleanWS, commentID, author, bodyText, resolve)
		if err != nil {
			return writeFailure(deps, g.jsonOut, exitError, "comment_error", err.Error())
		}
	}

	payload := map[string]any{
		"workspaceId":     cleanWS,
		"targetNode":      targetNode,
		"daemonConnected": useControl,
		"comment":         updated,
		"reply":           reply,
	}
	human := fmt.Sprintf("replied to %s (status=%s replies=%d)\n", updated.ID, updated.Status, len(updated.Replies))
	return writeSuccess(deps, g.jsonOut, payload, human)
}
