-- Widen columns Ghost's schema defines as fieldtype 'long' (LONGTEXT) but which are TEXT (64KB) in prod.
-- In-place metadata change is not possible TEXT->LONGTEXT; tables are small, copy is fast.
ALTER TABLE posts MODIFY mobiledoc LONGTEXT NULL, MODIFY lexical LONGTEXT NULL, MODIFY html LONGTEXT NULL, MODIFY plaintext LONGTEXT NULL;
ALTER TABLE post_revisions MODIFY lexical LONGTEXT NULL;
ALTER TABLE mobiledoc_revisions MODIFY mobiledoc LONGTEXT NULL;
ALTER TABLE emails MODIFY error_data LONGTEXT NULL, MODIFY html LONGTEXT NULL, MODIFY plaintext LONGTEXT NULL, MODIFY source LONGTEXT NULL;
ALTER TABLE snippets MODIFY mobiledoc LONGTEXT NOT NULL, MODIFY lexical LONGTEXT NULL;
ALTER TABLE comments MODIFY html LONGTEXT NULL;
ALTER TABLE automation_action_revisions MODIFY email_lexical LONGTEXT NULL;
ALTER TABLE welcome_email_automated_emails MODIFY lexical LONGTEXT NULL;
SELECT table_name, column_name, column_type, is_nullable FROM information_schema.columns
 WHERE table_schema='ghost' AND data_type='longtext' ORDER BY 1,2;
