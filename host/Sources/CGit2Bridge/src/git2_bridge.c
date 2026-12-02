#include "git2_bridge.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef MOBILECODE_HAS_LIBGIT2
#include <git2.h>
#endif

static void write_err(char *buf, size_t len, const char *msg) {
    if (!buf || len == 0) return;
    snprintf(buf, len, "%s", msg ? msg : "unknown error");
}

bool mc_git2_is_available(void) {
#ifdef MOBILECODE_HAS_LIBGIT2
    return true;
#else
    return false;
#endif
}

int mc_git2_global_init(void) {
#ifdef MOBILECODE_HAS_LIBGIT2
    return git_libgit2_init();
#else
    return 0;
#endif
}

void mc_git2_global_shutdown(void) {
#ifdef MOBILECODE_HAS_LIBGIT2
    git_libgit2_shutdown();
#endif
}

int mc_git2_worktree_add(const char *repo_path,
                         const char *worktree_name,
                         const char *worktree_path,
                         const char *branch_name,
                         char *err_buf,
                         size_t err_buf_len) {
#ifdef MOBILECODE_HAS_LIBGIT2
    git_repository *repo = NULL;
    git_object *head_obj = NULL;
    git_commit *head_commit = NULL;
    git_reference *branch_ref = NULL;
    git_worktree *wt = NULL;
    int rc = 0;

    if ((rc = git_repository_open(&repo, repo_path)) < 0) goto done;
    if ((rc = git_revparse_single(&head_obj, repo, "HEAD")) < 0) goto done;
    if ((rc = git_commit_lookup(&head_commit, repo, git_object_id(head_obj))) < 0) goto done;
    if ((rc = git_branch_create(&branch_ref, repo, branch_name, head_commit, 0)) < 0) goto done;

    git_worktree_add_options opts = GIT_WORKTREE_ADD_OPTIONS_INIT;
    opts.ref = branch_ref;
    rc = git_worktree_add(&wt, repo, worktree_name, worktree_path, &opts);

done:
    if (rc < 0) {
        const git_error *e = git_error_last();
        write_err(err_buf, err_buf_len, e ? e->message : "libgit2 worktree_add failed");
    }
    if (wt) git_worktree_free(wt);
    if (branch_ref) git_reference_free(branch_ref);
    if (head_commit) git_commit_free(head_commit);
    if (head_obj) git_object_free(head_obj);
    if (repo) git_repository_free(repo);
    return rc;
#else
    (void)repo_path;
    (void)worktree_name;
    (void)worktree_path;
    (void)branch_name;
    write_err(err_buf, err_buf_len, "libgit2 not linked in this build (MOBILECODE_HAS_LIBGIT2 unset)");
    return -ENOTSUP;
#endif
}

int mc_git2_worktree_prune(const char *repo_path,
                           const char *worktree_name,
                           char *err_buf,
                           size_t err_buf_len) {
#ifdef MOBILECODE_HAS_LIBGIT2
    git_repository *repo = NULL;
    git_worktree *wt = NULL;
    int rc = 0;

    if ((rc = git_repository_open(&repo, repo_path)) < 0) goto done;
    if ((rc = git_worktree_lookup(&wt, repo, worktree_name)) < 0) goto done;

    git_worktree_prune_options opts = GIT_WORKTREE_PRUNE_OPTIONS_INIT;
    opts.flags = GIT_WORKTREE_PRUNE_VALID | GIT_WORKTREE_PRUNE_WORKING_TREE;
    rc = git_worktree_prune(wt, &opts);

done:
    if (rc < 0) {
        const git_error *e = git_error_last();
        write_err(err_buf, err_buf_len, e ? e->message : "libgit2 worktree_prune failed");
    }
    if (wt) git_worktree_free(wt);
    if (repo) git_repository_free(repo);
    return rc;
#else
    (void)repo_path;
    (void)worktree_name;
    write_err(err_buf, err_buf_len, "libgit2 not linked in this build (MOBILECODE_HAS_LIBGIT2 unset)");
    return -ENOTSUP;
#endif
}

#ifdef MOBILECODE_HAS_LIBGIT2
typedef struct {
    char *data;
    size_t len;
    size_t cap;
} diff_buf_t;

static int diff_line_cb(const git_diff_delta *delta,
                        const git_diff_hunk *hunk,
                        const git_diff_line *line,
                        void *payload) {
    (void)delta;
    (void)hunk;
    diff_buf_t *b = (diff_buf_t *)payload;
    size_t need = b->len + line->content_len + 2;
    if (need > b->cap) {
        size_t new_cap = b->cap ? b->cap * 2 : 4096;
        while (new_cap < need) new_cap *= 2;
        char *tmp = (char *)realloc(b->data, new_cap);
        if (!tmp) return -1;
        b->data = tmp;
        b->cap = new_cap;
    }
    if (line->origin == GIT_DIFF_LINE_CONTEXT ||
        line->origin == GIT_DIFF_LINE_ADDITION ||
        line->origin == GIT_DIFF_LINE_DELETION) {
        b->data[b->len++] = line->origin;
    }
    memcpy(b->data + b->len, line->content, line->content_len);
    b->len += line->content_len;
    b->data[b->len] = '\0';
    return 0;
}
#endif

int mc_git2_diff_workdir_patch(const char *worktree_path,
                               char **out_patch,
                               char *err_buf,
                               size_t err_buf_len) {
    if (!out_patch) return -EINVAL;
    *out_patch = NULL;
#ifdef MOBILECODE_HAS_LIBGIT2
    git_repository *repo = NULL;
    git_diff *diff = NULL;
    diff_buf_t buf = {0};
    int rc = 0;

    if ((rc = git_repository_open(&repo, worktree_path)) < 0) goto done;
    git_diff_options opts = GIT_DIFF_OPTIONS_INIT;
    opts.flags = GIT_DIFF_INCLUDE_UNTRACKED | GIT_DIFF_SHOW_UNTRACKED_CONTENT;
    if ((rc = git_diff_index_to_workdir(&diff, repo, NULL, &opts)) < 0) goto done;
    rc = git_diff_print(diff, GIT_DIFF_FORMAT_PATCH, diff_line_cb, &buf);

done:
    if (rc < 0) {
        free(buf.data);
        const git_error *e = git_error_last();
        write_err(err_buf, err_buf_len, e ? e->message : "libgit2 diff failed");
    } else {
        *out_patch = buf.data ? buf.data : strdup("");
    }
    if (diff) git_diff_free(diff);
    if (repo) git_repository_free(repo);
    return rc;
#else
    (void)worktree_path;
    write_err(err_buf, err_buf_len, "libgit2 not linked in this build (MOBILECODE_HAS_LIBGIT2 unset)");
    return -ENOTSUP;
#endif
}

void mc_git2_free_string(char *str) {
    free(str);
}
